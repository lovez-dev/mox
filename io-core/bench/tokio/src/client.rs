use std::env;
use std::future::{poll_fn, Future};
use std::io::{self, Write};
use std::mem::size_of;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::task::Poll;
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::runtime::Builder;
use tokio::sync::watch;
use tokio::task::JoinHandle;
use tokio::time::{sleep_until, timeout, timeout_at, Instant};

const MAX_CLIENT_ALLOCATED_BYTES: usize = 256 * 1024 * 1024;
const MAX_CONNECTIONS: usize = 65_536;
const MAX_PAYLOAD_BYTES: usize = 16 * 1024 * 1024;
const TASK_ALLOCATION_RESERVE: usize = 4096;
const FIXED_ALLOCATION_RESERVE: usize = 16 * 1024;
const HISTOGRAM_BUCKETS: usize = 64;
const OPERATION_TIMEOUT: Duration = Duration::from_secs(5);
const READINESS_TIMEOUT: Duration = Duration::from_secs(30);
const CHECK_TIMEOUT: Duration = Duration::from_secs(10);
const LOAD_USAGE: &str = concat!(
    "usage: echo-load <port> <connections> <payload_bytes> ",
    "<warmup_seconds> <duration_seconds>"
);

#[derive(Clone, Copy)]
enum Phase {
    Waiting,
    Warmup { deadline: Instant },
    Measure { deadline: Instant },
}

#[derive(Clone, Copy)]
struct Options {
    port: u16,
    connections: usize,
    payload_bytes: usize,
    warmup: Duration,
    duration: Duration,
}

struct Stats {
    completed: u64,
    errors: u64,
    timeouts: u64,
    warmup_completed: u64,
    warmup_errors: u64,
    warmup_timeouts: u64,
    warmup_cutoffs: u64,
    measurement_cutoffs: u64,
    histogram: [u64; HISTOGRAM_BUCKETS],
}

impl Stats {
    fn new() -> Self {
        Self {
            completed: 0,
            errors: 0,
            timeouts: 0,
            warmup_completed: 0,
            warmup_errors: 0,
            warmup_timeouts: 0,
            warmup_cutoffs: 0,
            measurement_cutoffs: 0,
            histogram: [0; HISTOGRAM_BUCKETS],
        }
    }

    fn record_rtt(&mut self, elapsed: Duration) {
        let ns = elapsed.as_nanos().min(u64::MAX as u128) as u64;
        let bucket = if ns == 0 {
            0
        } else {
            (63 - ns.leading_zeros()) as usize
        };
        self.histogram[bucket] = self.histogram[bucket].saturating_add(1);
    }

    fn merge(&mut self, other: Self) {
        self.completed = self.completed.saturating_add(other.completed);
        self.errors = self.errors.saturating_add(other.errors);
        self.timeouts = self.timeouts.saturating_add(other.timeouts);
        self.warmup_completed = self.warmup_completed.saturating_add(other.warmup_completed);
        self.warmup_errors = self.warmup_errors.saturating_add(other.warmup_errors);
        self.warmup_timeouts = self.warmup_timeouts.saturating_add(other.warmup_timeouts);
        self.warmup_cutoffs = self.warmup_cutoffs.saturating_add(other.warmup_cutoffs);
        self.measurement_cutoffs = self
            .measurement_cutoffs
            .saturating_add(other.measurement_cutoffs);
        for (total, count) in self.histogram.iter_mut().zip(other.histogram) {
            *total = total.saturating_add(count);
        }
    }

    fn sample_count(&self) -> u64 {
        self.histogram
            .iter()
            .fold(0_u64, |total, count| total.saturating_add(*count))
    }

    fn quantile_upper_ns(&self, numerator: u64, denominator: u64) -> Option<u64> {
        let samples = self.sample_count();
        if samples == 0 {
            return None;
        }
        // Use u128 so the nearest-rank calculation cannot overflow for u64 counts.
        let rank = ((samples as u128 * numerator as u128 + denominator as u128 - 1)
            / denominator as u128) as u64;
        let mut cumulative = 0_u64;
        for (index, count) in self.histogram.iter().enumerate() {
            cumulative = cumulative.saturating_add(*count);
            if cumulative >= rank {
                return Some(if index == 63 {
                    u64::MAX
                } else {
                    (1_u64 << (index + 1)) - 1
                });
            }
        }
        Some(u64::MAX)
    }
}

#[derive(Default)]
struct ExchangeProgress {
    written: usize,
    read: usize,
    complete: bool,
}

struct Connection {
    stream: TcpStream,
    payload: Arc<Vec<u8>>,
    reply: Vec<u8>,
    stats: Stats,
    progress: ExchangeProgress,
    pending_warmup_deadline: Option<Instant>,
}

enum ExchangeResult {
    Completed(Instant),
    Cutoff,
    Error,
    Timeout,
}

async fn exchange(
    stream: &mut TcpStream,
    payload: &[u8],
    reply: &mut [u8],
    progress: &mut ExchangeProgress,
) -> io::Result<()> {
    // Borrowed split and stack-pinned futures allocate nothing per exchange. Poll both halves
    // to avoid a full-duplex deadlock when a large request fills both TCP send buffers.
    let (mut reader, mut writer) = stream.split();
    let ExchangeProgress {
        written,
        read,
        complete,
    } = progress;
    let write = async {
        while *written < payload.len() {
            let count = writer.write(&payload[*written..]).await?;
            if count == 0 {
                return Err(io::Error::new(io::ErrorKind::WriteZero, "echo write stalled"));
            }
            *written += count;
        }
        Ok::<(), io::Error>(())
    };
    let read = async {
        while *read < reply.len() {
            let count = reader.read(&mut reply[*read..]).await?;
            if count == 0 {
                return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "short echo"));
            }
            *read += count;
        }
        if reply != payload {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "echo payload mismatch",
            ));
        }
        Ok::<(), io::Error>(())
    };
    let mut write = std::pin::pin!(write);
    let mut read = std::pin::pin!(read);
    let mut write_done = false;
    let mut read_done = false;
    poll_fn(|context| {
        if !write_done {
            match write.as_mut().poll(context) {
                Poll::Ready(Ok(())) => write_done = true,
                Poll::Ready(Err(error)) => return Poll::Ready(Err(error)),
                Poll::Pending => {}
            }
        }
        if !read_done {
            match read.as_mut().poll(context) {
                Poll::Ready(Ok(())) => read_done = true,
                Poll::Ready(Err(error)) => return Poll::Ready(Err(error)),
                Poll::Pending => {}
            }
        }
        if write_done && read_done {
            Poll::Ready(Ok(()))
        } else {
            Poll::Pending
        }
    })
    .await?;
    *complete = true;
    Ok(())
}

impl Connection {
    async fn exchange_until(
        &mut self,
        phase_deadline: Instant,
        operation_deadline: Instant,
    ) -> ExchangeResult {
        let now = Instant::now();
        if now >= phase_deadline {
            return ExchangeResult::Cutoff;
        }
        // Tokio may poll immediately-ready IO before its timer; check the clock explicitly.
        if now >= operation_deadline {
            return ExchangeResult::Timeout;
        }
        let deadline = phase_deadline.min(operation_deadline);
        let result = timeout_at(
            deadline,
            exchange(
                &mut self.stream,
                self.payload.as_slice(),
                &mut self.reply,
                &mut self.progress,
            ),
        )
        .await;
        let finished = Instant::now();
        match result {
            Err(_) if operation_deadline < phase_deadline => ExchangeResult::Timeout,
            Err(_) => ExchangeResult::Cutoff,
            Ok(_) if finished >= phase_deadline => ExchangeResult::Cutoff,
            Ok(_) if finished >= operation_deadline => ExchangeResult::Timeout,
            Ok(Ok(())) => ExchangeResult::Completed(finished),
            Ok(Err(_)) => ExchangeResult::Error,
        }
    }

    async fn warmup(&mut self, deadline: Instant) -> bool {
        while Instant::now() < deadline {
            self.progress = ExchangeProgress::default();
            let operation_deadline = Instant::now() + OPERATION_TIMEOUT;
            match self.exchange_until(deadline, operation_deadline).await {
                ExchangeResult::Completed(_) => {
                    self.stats.warmup_completed = self.stats.warmup_completed.saturating_add(1);
                }
                ExchangeResult::Cutoff => {
                    self.stats.warmup_cutoffs = self.stats.warmup_cutoffs.saturating_add(1);
                    if !self.progress.complete {
                        self.pending_warmup_deadline = Some(operation_deadline);
                    }
                    return true;
                }
                ExchangeResult::Error => {
                    self.stats.warmup_errors += 1;
                    return false;
                }
                ExchangeResult::Timeout => {
                    self.stats.warmup_errors += 1;
                    self.stats.warmup_timeouts += 1;
                    return false;
                }
            }
        }
        true
    }

    async fn measured(mut self, deadline: Instant) -> Stats {
        // Finish a partial warmup frame using its original operation deadline. Its bytes and
        // latency never contribute to measured throughput or the measured RTT histogram.
        if let Some(operation_deadline) = self.pending_warmup_deadline.take() {
            match self.exchange_until(deadline, operation_deadline).await {
                ExchangeResult::Completed(_) => {
                    self.stats.warmup_completed = self.stats.warmup_completed.saturating_add(1);
                }
                ExchangeResult::Cutoff => {
                    self.stats.measurement_cutoffs += 1;
                    return self.stats;
                }
                ExchangeResult::Error => {
                    self.stats.warmup_errors += 1;
                    return self.stats;
                }
                ExchangeResult::Timeout => {
                    self.stats.warmup_errors += 1;
                    self.stats.warmup_timeouts += 1;
                    return self.stats;
                }
            }
        }

        while Instant::now() < deadline {
            self.progress = ExchangeProgress::default();
            let started = Instant::now();
            match self.exchange_until(deadline, started + OPERATION_TIMEOUT).await {
                ExchangeResult::Completed(finished) => {
                    self.stats.completed = self.stats.completed.saturating_add(1);
                    self.stats.record_rtt(finished.duration_since(started));
                }
                ExchangeResult::Cutoff => {
                    self.stats.measurement_cutoffs += 1;
                    break;
                }
                ExchangeResult::Error => {
                    self.stats.errors += 1;
                    break;
                }
                ExchangeResult::Timeout => {
                    self.stats.timeouts += 1;
                    break;
                }
            }
        }
        self.stats
    }
}

fn main() -> io::Result<()> {
    let mut args = env::args().skip(1);
    let first = args.next().ok_or_else(|| usage_error(LOAD_USAGE))?;
    if first == "--check" {
        let port = parse_port(&args.next().ok_or_else(|| usage_error("missing check port"))?)?;
        if args.next().is_some() {
            return Err(usage_error("usage: echo-load --check <port>"));
        }
        return make_runtime()?.block_on(validate(port));
    }

    let options = Options {
        port: parse_port(&first)?,
        connections: next_arg(&mut args, "connections")?,
        payload_bytes: next_arg(&mut args, "payload_bytes")?,
        warmup: Duration::from_secs(next_arg(&mut args, "warmup_seconds")?),
        duration: Duration::from_secs(next_arg(&mut args, "duration_seconds")?),
    };
    if args.next().is_some() {
        return Err(usage_error(LOAD_USAGE));
    }
    validate_options(options)?;
    make_runtime()?.block_on(measure(options))
}

fn make_runtime() -> io::Result<tokio::runtime::Runtime> {
    Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
}

fn usage_error(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn parse<T: std::str::FromStr>(text: &str, name: &str) -> io::Result<T> {
    text.parse()
        .map_err(|_| usage_error(&format!("invalid {name}: {text}")))
}

fn next_arg<T: std::str::FromStr>(
    args: &mut impl Iterator<Item = String>,
    name: &str,
) -> io::Result<T> {
    parse(&args.next().ok_or_else(|| usage_error(LOAD_USAGE))?, name)
}

fn parse_port(text: &str) -> io::Result<u16> {
    let port = parse(text, "port")?;
    if port == 0 {
        return Err(usage_error("port must be in 1..=65535"));
    }
    Ok(port)
}

fn allocation_budget(options: Options) -> Option<usize> {
    // Account for both phases at once: shared payload + preflight reply, all connection
    // replies and inline statistics, retained task results, stream/handle vectors, Arc
    // metadata, and fixed reservations for task/channel/output bookkeeping. This is a
    // checked application allocation budget, not an RSS or kernel socket memory limit.
    let per_connection = options
        .payload_bytes
        .checked_add(size_of::<Connection>())?
        .checked_add(size_of::<Stats>())?
        .checked_add(size_of::<TcpStream>())?
        .checked_add(size_of::<JoinHandle<Stats>>())?
        .checked_add(size_of::<watch::Receiver<Phase>>())?
        .checked_add(TASK_ALLOCATION_RESERVE)?;
    options
        .connections
        .checked_mul(per_connection)?
        .checked_add(options.payload_bytes.checked_mul(2)?)?
        .checked_add(size_of::<Vec<u8>>())?
        .checked_add(size_of::<usize>().checked_mul(2)?)?
        .checked_add(size_of::<Stats>())?
        .checked_add(FIXED_ALLOCATION_RESERVE)
}

fn validate_options(options: Options) -> io::Result<()> {
    if options.connections == 0
        || options.connections > MAX_CONNECTIONS
        || options.payload_bytes == 0
        || options.payload_bytes > MAX_PAYLOAD_BYTES
        || options.duration.is_zero()
    {
        return Err(usage_error(
            "limits: 1..=65536 connections, 1..=16777216 payload bytes, positive duration",
        ));
    }
    if allocation_budget(options).map_or(true, |bytes| bytes > MAX_CLIENT_ALLOCATED_BYTES) {
        return Err(usage_error("client allocation budget exceeds 256 MiB"));
    }
    if Instant::now()
        .checked_add(options.warmup)
        .and_then(|deadline| deadline.checked_add(options.duration))
        .is_none()
    {
        return Err(usage_error("warmup and duration exceed the monotonic clock range"));
    }
    Ok(())
}

fn server_address(port: u16) -> SocketAddr {
    SocketAddr::from((Ipv4Addr::LOCALHOST, port))
}

fn payload_byte(index: usize) -> u8 {
    index.wrapping_mul(31).wrapping_add(17).rem_euclid(251) as u8
}

fn make_payload(length: usize) -> Vec<u8> {
    (0..length).map(payload_byte).collect()
}

async fn connect_all(options: Options, payload: &[u8]) -> io::Result<Vec<TcpStream>> {
    let address = server_address(options.port);
    let deadline = Instant::now() + READINESS_TIMEOUT;
    let mut reply = vec![0_u8; options.payload_bytes];

    loop {
        let mut streams = Vec::with_capacity(options.connections);
        let mut retry = false;
        for _ in 0..options.connections {
            if Instant::now() >= deadline {
                return Err(readiness_timeout());
            }
            match timeout_at(deadline, TcpStream::connect(address)).await {
                Ok(Ok(stream)) => {
                    stream.set_nodelay(false)?;
                    streams.push(stream);
                }
                Ok(Err(_)) => {
                    retry = true;
                    break;
                }
                Err(_) => return Err(readiness_timeout()),
            }
        }

        if !retry {
            // Every requested socket must reach an echo task before warmup or MEASURE.
            for stream in &mut streams {
                if Instant::now() >= deadline {
                    return Err(readiness_timeout());
                }
                match timeout_at(deadline, preflight(stream, payload, &mut reply)).await {
                    Ok(Ok(())) => {}
                    Ok(Err(_)) => {
                        retry = true;
                        break;
                    }
                    Err(_) => return Err(readiness_timeout()),
                }
            }
        }

        if !retry && Instant::now() < deadline {
            return Ok(streams);
        }
        drop(streams);
        if Instant::now() >= deadline {
            return Err(readiness_timeout());
        }
        sleep_until(deadline.min(Instant::now() + Duration::from_millis(50))).await;
    }
}

fn readiness_timeout() -> io::Error {
    io::Error::new(
        io::ErrorKind::TimedOut,
        "30-second readiness deadline expired while connecting/preflighting all sockets",
    )
}

async fn preflight(stream: &mut TcpStream, payload: &[u8], reply: &mut [u8]) -> io::Result<()> {
    let mut progress = ExchangeProgress::default();
    exchange(stream, payload, reply, &mut progress).await
}

async fn measure(options: Options) -> io::Result<()> {
    // Arc<Vec<_>> shares the original allocation without the transient copy of Vec -> Arc<[_]>.
    let payload = Arc::new(make_payload(options.payload_bytes));
    let streams = connect_all(options, payload.as_slice()).await?;
    let (phase_tx, phase_rx) = watch::channel(Phase::Waiting);
    let mut tasks: Vec<JoinHandle<Stats>> = Vec::with_capacity(options.connections);

    for stream in streams {
        let connection = Connection {
            stream,
            payload: payload.clone(),
            reply: vec![0_u8; options.payload_bytes],
            stats: Stats::new(),
            progress: ExchangeProgress::default(),
            pending_warmup_deadline: None,
        };
        tasks.push(tokio::spawn(run_connection(connection, phase_rx.clone())));
    }
    // The coordinator must not keep an unused receiver alive and hide worker exits.
    drop(phase_rx);
    let warmup_deadline = Instant::now()
        .checked_add(options.warmup)
        .ok_or_else(|| usage_error("warmup exceeds the monotonic clock range"))?;
    phase_tx
        .send(Phase::Warmup {
            deadline: warmup_deadline,
        })
        .map_err(|_| io::Error::other("client tasks exited before warmup"))?;
    sleep_until(warmup_deadline).await;

    let measure_start = Instant::now();
    let measure_deadline = measure_start
        .checked_add(options.duration)
        .ok_or_else(|| usage_error("duration exceeds the monotonic clock range"))?;
    {
        let stderr = io::stderr();
        let mut marker = stderr.lock();
        writeln!(marker, "MEASURE")?;
        marker.flush()?;
    }
    phase_tx
        .send(Phase::Measure {
            deadline: measure_deadline,
        })
        .map_err(|_| io::Error::other("client tasks exited before measurement"))?;

    sleep_until(measure_deadline).await;
    let elapsed = measure_start.elapsed();
    let mut total = Stats::new();
    for task in tasks {
        match task.await {
            Ok(stats) => total.merge(stats),
            Err(_) => total.errors = total.errors.saturating_add(1),
        }
    }
    report(options, elapsed, &total)?;
    if total.errors != 0 || total.timeouts != 0 || total.warmup_errors != 0 {
        return Err(io::Error::other("one or more echo connections failed"));
    }
    Ok(())
}

fn report(options: Options, elapsed: Duration, total: &Stats) -> io::Result<()> {
    // Count only completed payloads, over the exact scheduled measurement window.
    let seconds = options.duration.as_secs_f64();
    let completed_per_second = total.completed as f64 / seconds;
    let bytes_per_second = completed_per_second * options.payload_bytes as f64;
    let stdout = io::stdout();
    let mut output = io::BufWriter::new(stdout.lock());
    write!(
        output,
        "{{\"completed\":{},\"sample_count\":{},\"completed_per_second\":{:.3},\
         \"bytes_per_second\":{:.3},\"payload_bytes_per_second\":{:.3},\
         \"p50_ns\":{},\"p95_ns\":{},\"p99_ns\":{},\"errors\":{},\"timeouts\":{},\
         \"warmup_completed\":{},\"warmup_errors\":{},\"warmup_timeouts\":{},\
         \"warmup_cutoffs\":{},\"measurement_cutoffs\":{},\"connections\":{},\
         \"payload_bytes\":{},\"warmup_seconds\":{},\"duration_seconds\":{},\
         \"elapsed_seconds\":{:.6},\"operation_timeout_seconds\":{},\
         \"allocation_budget_bytes\":{},\"rtt_histogram\":[",
        total.completed,
        total.sample_count(),
        completed_per_second,
        bytes_per_second,
        bytes_per_second,
        json_number(total.quantile_upper_ns(50, 100)),
        json_number(total.quantile_upper_ns(95, 100)),
        json_number(total.quantile_upper_ns(99, 100)),
        total.errors,
        total.timeouts,
        total.warmup_completed,
        total.warmup_errors,
        total.warmup_timeouts,
        total.warmup_cutoffs,
        total.measurement_cutoffs,
        options.connections,
        options.payload_bytes,
        options.warmup.as_secs(),
        options.duration.as_secs(),
        elapsed.as_secs_f64(),
        OPERATION_TIMEOUT.as_secs(),
        allocation_budget(options).unwrap_or(usize::MAX),
    )?;
    for (index, count) in total.histogram.iter().enumerate() {
        if index != 0 {
            write!(output, ",")?;
        }
        write!(output, "{count}")?;
    }
    writeln!(output, "]}}")?;
    output.flush()
}

fn json_number(value: Option<u64>) -> String {
    value.map_or_else(|| "null".to_owned(), |number| number.to_string())
}

async fn run_connection(mut connection: Connection, mut phase: watch::Receiver<Phase>) -> Stats {
    let live = loop {
        // Release the watch Borrow guard before any await, including measured().
        let current = *phase.borrow();
        match current {
            Phase::Warmup { deadline } => break connection.warmup(deadline).await,
            Phase::Measure { deadline } => return connection.measured(deadline).await,
            Phase::Waiting => {}
        }
        if phase.changed().await.is_err() {
            connection.stats.warmup_errors += 1;
            return connection.stats;
        }
    };

    loop {
        let current = *phase.borrow();
        if let Phase::Measure { deadline } = current {
            return if live {
                connection.measured(deadline).await
            } else {
                connection.stats
            };
        }
        if phase.changed().await.is_err() {
            connection.stats.warmup_errors += 1;
            return connection.stats;
        }
    }
}

async fn validate(port: u16) -> io::Result<()> {
    let address = server_address(port);
    let stream = timeout(CHECK_TIMEOUT, TcpStream::connect(address))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "connect timed out"))??;
    stream.set_nodelay(false)?;
    let bytes = timeout(CHECK_TIMEOUT, validate_stream(stream))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "half-close validation timed out"))??;
    println!(
        "{{\"check\":\"ok\",\"bytes\":{},\"fragmented_writes\":5,\
         \"half_close\":true,\"eof\":true}}",
        bytes,
    );
    io::stdout().flush()
}

async fn validate_stream(mut stream: TcpStream) -> io::Result<usize> {
    let payload = make_payload(65_536);
    let fragment_ends = [1, 3, 10, 41, payload.len()];
    let mut fragment_start = 0;
    for fragment_end in fragment_ends {
        stream
            .write_all(&payload[fragment_start..fragment_end])
            .await?;
        fragment_start = fragment_end;
        tokio::task::yield_now().await;
    }

    stream.shutdown().await?;
    // Read exactly the bounded expected payload, then at most one byte to require EOF.
    let mut echoed = vec![0_u8; payload.len()];
    stream.read_exact(&mut echoed).await?;
    if echoed != payload {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "fragmented half-close echo mismatch",
        ));
    }
    let mut extra = [0_u8; 1];
    if stream.read(&mut extra).await? != 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "unexpected bytes after complete echo",
        ));
    }
    Ok(echoed.len())
}

use std::env;
use std::io::{self, Write};
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpSocket, TcpStream};
use tokio::runtime::Builder;
use tokio::sync::Semaphore;

const MAX_BUFFERED_BYTES: usize = 1024 * 1024 * 1024;

fn argument<T: std::str::FromStr>(text: &str, name: &str) -> io::Result<T> {
    text.parse().map_err(|_| {
        io::Error::new(io::ErrorKind::InvalidInput, format!("invalid {name}: {text}"))
    })
}

fn main() -> io::Result<()> {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() != 3 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "usage: tokio-echo <port> <max_connections> <buffer_bytes>",
        ));
    }

    let port: u16 = argument(&args[0], "port")?;
    let max_connections: usize = argument(&args[1], "max_connections")?;
    let buffer_bytes: usize = argument(&args[2], "buffer_bytes")?;
    if max_connections == 0
        || max_connections > 65_536
        || buffer_bytes == 0
        || buffer_bytes > 16 * 1024 * 1024
        || max_connections.checked_mul(buffer_bytes).is_none()
        || max_connections * buffer_bytes > MAX_BUFFERED_BYTES
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "connection/buffer limit exceeded (at most 1 GiB of application buffers)",
        ));
    }

    // Only this OS thread drives the server. No blocking pool jobs are submitted.
    let runtime = Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()?;
    runtime.block_on(serve(port, max_connections, buffer_bytes))
}

async fn serve(port: u16, max_connections: usize, buffer_bytes: usize) -> io::Result<()> {
    let socket = TcpSocket::new_v4()?;
    socket.set_reuseaddr(true)?;
    socket.bind(SocketAddr::from((Ipv4Addr::LOCALHOST, port)))?;
    let listener = socket.listen(128)?;
    let permits = Arc::new(Semaphore::new(max_connections));

    eprintln!(
        "CONFIG runtime=current_thread workers=1 max_connections={} buffer_bytes={} \
         backlog=128 nodelay=false socket_buffers=os_default",
        max_connections, buffer_bytes,
    );
    eprintln!("READY {}", listener.local_addr()?.port());
    io::stderr().flush()?;

    loop {
        // Reserve capacity before accept: no unbounded task/accepted-socket queue.
        let permit = permits
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| io::Error::other("connection admission closed"))?;
        let (stream, _) = match listener.accept().await {
            Ok(connection) => connection,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) if error.kind() == io::ErrorKind::ConnectionAborted => continue,
            Err(error) => return Err(error),
        };
        stream.set_nodelay(false)?;
        tokio::spawn(async move {
            // Exactly one buffer allocation and one task per admitted connection.
            // Connection failures close this socket; the load client reports them.
            let _permit = permit;
            let _ = echo(stream, buffer_bytes).await;
        });
    }
}

async fn echo(mut stream: TcpStream, buffer_bytes: usize) -> io::Result<()> {
    let mut buffer = vec![0_u8; buffer_bytes];
    loop {
        let received = match stream.read(&mut buffer).await {
            Ok(0) => break,
            Ok(received) => received,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };
        // write_all handles partial writes and WriteZero without allocating.
        stream.write_all(&buffer[..received]).await?;
    }

    // A peer write-half-close must not discard the final echoed bytes.
    stream.shutdown().await
}

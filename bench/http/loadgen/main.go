// Compiled, validating HTTP/1.1 closed-loop load generator. Timed mode is CI-only.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/bits"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

type exchange struct {
	request     []byte
	body        []byte
	contentType string
}

type histogram [2048]uint64

// Thirty-two subdivisions per power of two give an upper-bound error <= 3.125%.
func (h *histogram) add(nanos uint64) {
	if nanos == 0 {
		nanos = 1
	}
	exponent := bits.Len64(nanos) - 1
	base := uint64(1) << exponent
	fraction := (nanos - base) * 32 / base
	h[exponent*32+int(fraction)]++
}

func (h *histogram) percentile(total uint64, percent uint64) uint64 {
	target := (total*percent + 99) / 100
	if target == 0 {
		return 0
	}
	var seen uint64
	for index, count := range h {
		seen += count
		if seen >= target {
			exponent, fraction := index/32, index%32
			base := uint64(1) << exponent
			return base + (base*uint64(fraction+1)+31)/32
		}
	}
	return 0
}

type workerResult struct {
	count      uint64
	errors     uint64
	firstError string
	latency    histogram
}

type result struct {
	Workload          string    `json:"workload"`
	Connections       int       `json:"connections"`
	Pipeline          int       `json:"pipeline"`
	ElapsedSeconds    float64   `json:"elapsed_seconds"`
	Requests          uint64    `json:"requests"`
	Errors            uint64    `json:"errors"`
	FirstError        string    `json:"first_error,omitempty"`
	RequestsPerSecond float64   `json:"requests_per_second"`
	P50NS             uint64    `json:"p50_ns"`
	P95NS             uint64    `json:"p95_ns"`
	P99NS             uint64    `json:"p99_ns"`
	LatencyHistogram  histogram `json:"latency_histogram"`
}

func fixture(workload string, sequence int) exchange {
	target, method, contentType := "/"+workload, "GET", "text/plain"
	var expected, payload []byte
	switch workload {
	case "plain":
		expected = []byte("Hello, World!")
	case "json":
		expected = []byte(`{"message":"Hello, World!"}`)
		contentType = "application/json"
	case "parameter":
		id := strconv.Itoa(100000 + sequence%256)
		target, expected = "/users/"+id, []byte(id)
	case "echo":
		method, contentType = "POST", "application/octet-stream"
		payload = make([]byte, 1024)
		for index := range payload {
			payload[index] = byte((index + sequence) % 251)
		}
		expected = payload
	default:
		panic("unknown workload")
	}
	head := fmt.Sprintf("%s %s HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n", method, target)
	if method == "POST" {
		head += fmt.Sprintf("Content-Type: application/octet-stream\r\nContent-Length: %d\r\n", len(payload))
	}
	request := append([]byte(head+"\r\n"), payload...)
	return exchange{request, expected, contentType}
}

// The same bounded parser is used for every server. Content-Length framing and
// keepalive are required; excess or missing bytes desynchronize the next response
// and fail validation rather than being counted as successful work.
func readResponse(reader *bufio.Reader, expected exchange, body []byte) error {
	status, err := reader.ReadSlice('\n')
	if err != nil {
		return err
	}
	if !bytes.Equal(status, []byte("HTTP/1.1 200 OK\r\n")) {
		return fmt.Errorf("unexpected status: %q", status)
	}
	length, contentTypeSeen := -1, false
	headerBytes := len(status)
	for {
		line, err := reader.ReadSlice('\n')
		if err != nil {
			return err
		}
		headerBytes += len(line)
		if headerBytes > 16384 {
			return errors.New("headers exceed 16 KiB")
		}
		if bytes.Equal(line, []byte("\r\n")) {
			break
		}
		if len(line) < 3 || !bytes.HasSuffix(line, []byte("\r\n")) {
			return errors.New("invalid header framing")
		}
		name, value, found := bytes.Cut(line[:len(line)-2], []byte(":"))
		if !found {
			return errors.New("invalid header")
		}
		value = bytes.TrimSpace(value)
		switch {
		case bytes.EqualFold(name, []byte("Content-Length")):
			if length != -1 {
				return errors.New("duplicate content length")
			}
			length, err = strconv.Atoi(string(value))
			if err != nil {
				return err
			}
		case bytes.EqualFold(name, []byte("Content-Type")):
			if contentTypeSeen || !bytes.Equal(value, []byte(expected.contentType)) {
				return fmt.Errorf("unexpected content type: %q", value)
			}
			contentTypeSeen = true
		case bytes.EqualFold(name, []byte("Transfer-Encoding")):
			return errors.New("unexpected transfer encoding")
		case bytes.EqualFold(name, []byte("Connection")) && bytes.EqualFold(value, []byte("close")):
			return errors.New("keepalive was not preserved")
		}
	}
	if !contentTypeSeen || length != len(expected.body) || length > len(body) {
		return fmt.Errorf("unexpected response framing: length=%d content-type=%v", length, contentTypeSeen)
	}
	if _, err := io.ReadFull(reader, body[:length]); err != nil {
		return err
	}
	if !bytes.Equal(body[:length], expected.body) {
		return errors.New("response body differs")
	}
	return nil
}

func writeAll(conn net.Conn, payload []byte) error {
	for len(payload) > 0 {
		count, err := conn.Write(payload)
		if err != nil {
			return err
		}
		if count == 0 {
			return io.ErrNoProgress
		}
		payload = payload[count:]
	}
	return nil
}

func runConnection(conn net.Conn, fixtures []exchange, pipeline int, stop time.Time) workerResult {
	var output workerResult
	reader := bufio.NewReaderSize(conn, 32768)
	body := make([]byte, 4096)
	batch := make([]byte, 0, pipeline*2048)
	sequence := 0
	fail := func(err error) workerResult {
		output.errors++
		output.firstError = err.Error()
		return output
	}
	for time.Now().Before(stop) {
		batch = batch[:0]
		for index := 0; index < pipeline; index++ {
			batch = append(batch, fixtures[(sequence+index)%len(fixtures)].request...)
		}
		started := time.Now()
		if err := conn.SetDeadline(started.Add(5 * time.Second)); err != nil {
			return fail(err)
		}
		if err := writeAll(conn, batch); err != nil {
			return fail(err)
		}
		for index := 0; index < pipeline; index++ {
			expected := fixtures[(sequence+index)%len(fixtures)]
			if err := readResponse(reader, expected, body); err != nil {
				return fail(err)
			}
			output.latency.add(uint64(time.Since(started).Nanoseconds()))
			output.count++
		}
		sequence += pipeline
	}
	return output
}

func main() {
	workload := flag.String("workload", "plain", "plain, json, parameter, echo")
	connections := flag.Int("connections", 64, "persistent TCP connections")
	pipeline := flag.Int("pipeline", 1, "requests in flight per connection")
	duration := flag.Duration("duration", 10*time.Second, "measurement duration")
	flag.Parse()
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("GITHUB_RUN_ID") == "" {
		fmt.Fprintln(os.Stderr, "Timed HTTP performance tests run only in GitHub Actions")
		os.Exit(2)
	}
	if !strings.Contains("|plain|json|parameter|echo|", "|"+*workload+"|") ||
		*connections < 1 || *connections > 256 || *pipeline < 1 || *pipeline > 32 || *duration <= 0 {
		fmt.Fprintln(os.Stderr, "invalid workload or load parameters")
		os.Exit(2)
	}
	// Establish all connections before starting the common measurement clock.
	conns := make([]net.Conn, *connections)
	for index := range conns {
		conn, err := net.DialTimeout("tcp", "127.0.0.1:8080", 5*time.Second)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		conns[index] = conn
		defer conn.Close()
	}
	start := make(chan struct{})
	outputs := make(chan workerResult, *connections)
	var stop time.Time
	var ready sync.WaitGroup
	ready.Add(*connections)
	fixtures := make([]exchange, 256)
	for index := range fixtures {
		fixtures[index] = fixture(*workload, index)
	}
	for _, conn := range conns {
		go func(conn net.Conn) {
			ready.Done()
			<-start
			outputs <- runConnection(conn, fixtures, *pipeline, stop)
		}(conn)
	}
	ready.Wait()
	started := time.Now()
	stop = started.Add(*duration)
	close(start)
	output := result{Workload: *workload, Connections: *connections, Pipeline: *pipeline}
	for range conns {
		worker := <-outputs
		output.Requests += worker.count
		output.Errors += worker.errors
		if output.FirstError == "" {
			output.FirstError = worker.firstError
		}
		for index, count := range worker.latency {
			output.LatencyHistogram[index] += count
		}
	}
	output.ElapsedSeconds = time.Since(started).Seconds()
	output.RequestsPerSecond = float64(output.Requests) / output.ElapsedSeconds
	output.P50NS = output.LatencyHistogram.percentile(output.Requests, 50)
	output.P95NS = output.LatencyHistogram.percentile(output.Requests, 95)
	output.P99NS = output.LatencyHistogram.percentile(output.Requests, 99)
	if err := json.NewEncoder(os.Stdout).Encode(output); err != nil {
		panic(err)
	}
	if output.Errors != 0 || output.Requests == 0 {
		os.Exit(1)
	}
}

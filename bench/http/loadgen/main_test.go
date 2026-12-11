package main

import (
	"bufio"
	"bytes"
	"fmt"
	"strings"
	"testing"
)

func responseBytes(expected exchange) []byte {
	head := fmt.Sprintf("HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %d\r\n\r\n",
		expected.contentType, len(expected.body))
	return append([]byte(head), expected.body...)
}

func TestResponseParserPreservesPipelineBoundaries(t *testing.T) {
	var payload []byte
	fixtures := []exchange{fixture("echo", 19), fixture("parameter", 23), fixture("json", 0)}
	for _, expected := range fixtures {
		payload = append(payload, responseBytes(expected)...)
	}
	reader := bufio.NewReaderSize(bytes.NewReader(payload), 128)
	for _, expected := range fixtures {
		if err := readResponse(reader, expected, make([]byte, 4096)); err != nil {
			t.Fatal(err)
		}
	}
	if reader.Buffered() != 0 {
		t.Fatal("parser did not consume exactly the three responses")
	}
}

func TestResponseParserRejectsInvalidResponses(t *testing.T) {
	expected := fixture("plain", 0)
	valid := string(responseBytes(expected))
	cases := map[string]string{
		"wrong status":       strings.Replace(valid, "200 OK", "500 Internal Server Error", 1),
		"wrong content type": strings.Replace(valid, "text/plain", "application/json", 1),
		"wrong body":         strings.Replace(valid, "Hello, World!", "Hello, world!", 1),
		"wrong length":       strings.Replace(valid, "Content-Length: 13", "Content-Length: 14", 1),
		"truncated body":     valid[:len(valid)-1],
		"missing length":     strings.Replace(valid, "Content-Length: 13\r\n", "", 1),
		"negative length":    strings.Replace(valid, "Content-Length: 13", "Content-Length: -1", 1),
		"duplicate length":   strings.Replace(valid, "Content-Length: 13", "Content-Length: 13\r\nContent-Length: 13", 1),
		"chunked":            strings.Replace(valid, "Content-Length: 13", "Transfer-Encoding: chunked", 1),
		"connection closed":  strings.Replace(valid, "Content-Length: 13", "Content-Length: 13\r\nConnection: close", 1),
	}
	for name, payload := range cases {
		t.Run(name, func(t *testing.T) {
			reader := bufio.NewReader(strings.NewReader(payload))
			if err := readResponse(reader, expected, make([]byte, 4096)); err == nil {
				t.Fatal("invalid response was accepted")
			}
		})
	}
}

func TestDynamicFixturesVaryParametersAndBinaryBodies(t *testing.T) {
	left, right := fixture("parameter", 0), fixture("parameter", 1)
	if bytes.Equal(left.request, right.request) || bytes.Equal(left.body, right.body) {
		t.Fatal("parameter workload is constant")
	}
	left, right = fixture("echo", 0), fixture("echo", 1)
	if len(left.body) != 1024 || bytes.Equal(left.body, right.body) || !bytes.Contains(left.body, []byte{0}) {
		t.Fatal("echo workload must vary and include binary bytes")
	}
}

func TestHistogramPercentilesHaveBoundedError(t *testing.T) {
	var samples histogram
	for nanos := uint64(1); nanos <= 10000; nanos++ {
		samples.add(nanos)
	}
	for _, percent := range []uint64{50, 95, 99} {
		exact := 100 * percent
		estimate := samples.percentile(10000, percent)
		if estimate < exact || estimate > exact+exact/32+1 {
			t.Fatalf("p%d estimate %d exceeds upper-bound tolerance for %d", percent, estimate, exact)
		}
	}
	if samples.percentile(0, 99) != 0 {
		t.Fatal("empty histogram must return zero")
	}
}

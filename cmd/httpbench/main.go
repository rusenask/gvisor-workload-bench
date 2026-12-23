// Command httpbench benchmarks either an embedded Go net/http loopback server
// or an external HTTP URL (-url) with concurrent HTTP/1.1 keep-alive workers.
package main

import (
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	targetURL := flag.String("url", "", "optional external HTTP URL to benchmark (default: built-in Go net/http server)")
	workers := flag.Int("workers", 16, "number of concurrent HTTP/1.1 keep-alive workers")
	requests := flag.Int("requests", 32000, "total GET requests across all workers")
	flag.Parse()

	url := *targetURL
	if url == "" {
		payload := []byte("ok:gvisor-workload-bench-http-response-payload-64-bytes-01234567\n")
		mux := http.NewServeMux()
		mux.HandleFunc("/ping", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/plain")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload)
		})

		ln, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			fmt.Fprintf(os.Stderr, "listen: %v\n", err)
			os.Exit(1)
		}
		srv := &http.Server{Handler: mux}
		go func() { _ = srv.Serve(ln) }()
		defer srv.Close()
		url = "http://" + ln.Addr().String() + "/ping"
	}

	perWorker := *requests / *workers
	var completed atomic.Int64
	var failed atomic.Int64

	tr := &http.Transport{
		MaxIdleConns:        *workers * 2,
		MaxIdleConnsPerHost: *workers * 2,
		DisableCompression:  true,
	}
	client := &http.Client{Transport: tr, Timeout: 30 * time.Second}

	// Wait for server readiness (supports external servers like uvicorn).
	var readyErr error
	for i := 0; i < 150; i++ {
		resp, err := client.Get(url)
		if err == nil {
			_, _ = io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				readyErr = nil
				break
			}
			readyErr = fmt.Errorf("status %d", resp.StatusCode)
		} else {
			readyErr = err
		}
		time.Sleep(50 * time.Millisecond)
	}
	if readyErr != nil {
		fmt.Fprintf(os.Stderr, "warmup %s: %v\n", url, readyErr)
		os.Exit(1)
	}

	start := time.Now()
	var wg sync.WaitGroup
	wg.Add(*workers)
	for i := 0; i < *workers; i++ {
		go func() {
			defer wg.Done()
			buf := make([]byte, 512)
			for j := 0; j < perWorker; j++ {
				r, err := client.Get(url)
				if err != nil {
					failed.Add(1)
					return
				}
				for {
					_, rerr := r.Body.Read(buf)
					if rerr != nil {
						break
					}
				}
				r.Body.Close()
				if r.StatusCode != http.StatusOK {
					failed.Add(1)
					return
				}
				completed.Add(1)
			}
		}()
	}
	wg.Wait()
	elapsed := time.Since(start)
	tr.CloseIdleConnections()

	if f := failed.Load(); f > 0 {
		fmt.Fprintf(os.Stderr, "httpbench failed: %d errors\n", f)
		os.Exit(1)
	}
	tot := completed.Load()
	rps := float64(tot) / elapsed.Seconds()
	fmt.Printf("httpbench_ok workers=%d requests=%d elapsed=%.3fs rps=%.0f\n",
		*workers, tot, elapsed.Seconds(), rps)
}

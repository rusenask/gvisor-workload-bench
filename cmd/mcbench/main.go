// Command mcbench drives a real memcached server over loopback TCP or Unix
// sockets using the standard Memcached ASCII protocol across concurrent workers.
package main

import (
	"bufio"
	"flag"
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	network := flag.String("net", "tcp4", "network type: tcp4 or unix")
	addr := flag.String("addr", "127.0.0.1:11211", "memcached address or unix socket path")
	workers := flag.Int("workers", 16, "concurrent client connections")
	ops := flag.Int("ops", 80000, "total GET operations across all workers")
	keys := flag.Int("keys", 256, "number of distinct keys preloaded")
	flag.Parse()

	// Wait briefly for memcached to start accepting connections.
	var seedConn net.Conn
	var err error
	for i := 0; i < 50; i++ {
		seedConn, err = net.DialTimeout(*network, *addr, 2*time.Second)
		if err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "connect %s://%s: %v\n", *network, *addr, err)
		os.Exit(1)
	}

	// Preload keys.
	val := strings.Repeat("v", 64)
	br := bufio.NewReader(seedConn)
	for k := 0; k < *keys; k++ {
		cmd := fmt.Sprintf("set key_%d 0 0 %d\r\n%s\r\n", k, len(val), val)
		if _, err := seedConn.Write([]byte(cmd)); err != nil {
			fmt.Fprintf(os.Stderr, "seed write: %v\n", err)
			os.Exit(1)
		}
		line, err := br.ReadString('\n')
		if err != nil || !strings.HasPrefix(line, "STORED") {
			fmt.Fprintf(os.Stderr, "seed reply: %q err=%v\n", line, err)
			os.Exit(1)
		}
	}
	seedConn.Close()

	perWorker := *ops / *workers
	var completed atomic.Int64
	var failed atomic.Int64

	start := time.Now()
	var wg sync.WaitGroup
	wg.Add(*workers)
	for w := 0; w < *workers; w++ {
		go func(id int) {
			defer wg.Done()
			c, err := net.DialTimeout(*network, *addr, 5*time.Second)
			if err != nil {
				failed.Add(1)
				return
			}
			defer c.Close()
			r := bufio.NewReaderSize(c, 4096)
			for i := 0; i < perWorker; i++ {
				k := (id*31 + i) % *keys
				req := fmt.Sprintf("get key_%d\r\n", k)
				if _, err := c.Write([]byte(req)); err != nil {
					failed.Add(1)
					return
				}
				l1, err := r.ReadString('\n')
				if err != nil || !strings.HasPrefix(l1, "VALUE ") {
					failed.Add(1)
					return
				}
				// Value payload line + END line.
				if _, err := r.ReadString('\n'); err != nil {
					failed.Add(1)
					return
				}
				l3, err := r.ReadString('\n')
				if err != nil || !strings.HasPrefix(l3, "END") {
					failed.Add(1)
					return
				}
				completed.Add(1)
			}
		}(w)
	}
	wg.Wait()
	elapsed := time.Since(start)

	if f := failed.Load(); f > 0 {
		fmt.Fprintf(os.Stderr, "mcbench failed: %d errors\n", f)
		os.Exit(1)
	}
	tot := completed.Load()
	rps := float64(tot) / elapsed.Seconds()
	fmt.Printf("mcbench_ok workers=%d ops=%d elapsed=%.3fs ops_per_sec=%.0f\n",
		*workers, tot, elapsed.Seconds(), rps)
}

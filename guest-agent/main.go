// guest-agent/main.go
// 制御面: vsock:5000 で 1 接続 1 件の JSON リクエストを受け、JSON で返す。
// 初回接続は {"type":"hello","token":"..."} とし、正しいトークンを提示した
// ホストにだけ以降の exec を許可する（接続単位ではなくプロセス単位で認証する:
// vsock に届くのはホストの runner だけだが、多層防御として必須とする）。
package main

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/json"
	"log"
	"net"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/mdlayher/vsock"
)

type Request struct {
	Type    string `json:"type"` // "hello" | "exec" | "ping"
	Token   string `json:"token,omitempty"`
	WorkDir string `json:"work_dir,omitempty"`
	Cmd     string `json:"cmd,omitempty"`
	Timeout int    `json:"timeout_sec,omitempty"` // 0 = 30, 上限 300
}

type Response struct {
	OK       bool   `json:"ok"`
	ExitCode int    `json:"exit_code"`
	Stdout   string `json:"stdout"`
	Stderr   string `json:"stderr"`
	Error    string `json:"error,omitempty"`
}

const maxOutput = 1 << 20 // 1 MiB で打ち切る（vsock をログで埋めない）

type cappedBuffer struct {
	mu  sync.Mutex
	buf []byte
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock(); defer b.mu.Unlock()
	if len(b.buf) < maxOutput {
		n := maxOutput - len(b.buf)
		if n > len(p) { n = len(p) }
		b.buf = append(b.buf, p[:n]...)
	}
	return len(p), nil
}
func (b *cappedBuffer) String() string { b.mu.Lock(); defer b.mu.Unlock(); return string(b.buf) }

var (
	expectedToken string
	authed        bool
	mu            sync.Mutex
)

func handle(c net.Conn) {
	defer c.Close()
	var req Request
	dec := json.NewDecoder(bufio.NewReader(c))
	if err := dec.Decode(&req); err != nil { return }
	enc := json.NewEncoder(c)

	mu.Lock()
	if req.Type == "hello" {
		if subtle.ConstantTimeCompare([]byte(req.Token), []byte(expectedToken)) == 1 {
			authed = true
			mu.Unlock(); enc.Encode(Response{OK: true}); return
		}
		mu.Unlock(); enc.Encode(Response{OK: false, Error: "bad token"}); return
	}
	ok := authed
	mu.Unlock()
	if !ok { enc.Encode(Response{OK: false, Error: "not authenticated"}); return }

	switch req.Type {
	case "ping":
		enc.Encode(Response{OK: true, Stdout: "pong"})
	case "exec":
		to := req.Timeout
		if to <= 0 { to = 30 }
		if to > 300 { to = 300 }
		ctx, cancel := context.WithTimeout(context.Background(), time.Duration(to)*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, "sh", "-c", req.Cmd)
		if req.WorkDir != "" { cmd.Dir = req.WorkDir }
		var outBuf, errBuf cappedBuffer
		cmd.Stdout = &outBuf; cmd.Stderr = &errBuf
		err := cmd.Run()
		resp := Response{OK: err == nil, Stdout: outBuf.String(), Stderr: errBuf.String()}
		if ee, isExit := err.(*exec.ExitError); isExit { resp.ExitCode = ee.ExitCode() } else if err != nil {
			resp.ExitCode = -1; resp.Error = err.Error()
		}
		enc.Encode(resp)
	default:
		enc.Encode(Response{OK: false, Error: "unknown type"})
	}
}

func main() {
	// トークンはファイルで受け取る（cmdline には載せない。§2 D4）
	// /init が起動直後に vsock 経由ではなく virtiofs でもディスクでもない
	// 経路で渡せないため、初回 hello の token をそのまま正とするのではなく、
	// 環境変数 AGENT_TOKEN_FILE が指すファイル（initrd 内に含めず、
	// /persist 配下にホストが disk.img 経由で事前に書いたもの）を読む。
	path := os.Getenv("AGENT_TOKEN_FILE")
	if path == "" { path = "/persist/agent.token" }
	b, err := os.ReadFile(path)
	if err != nil { log.Fatalf("token file: %v", err) }
	expectedToken = strings.TrimSpace(string(b))

	l, err := vsock.Listen(5000, nil)
	if err != nil { log.Fatalf("listen: %v", err) }
	log.Println("guest-agent listening on vsock:5000")
	for {
		c, err := l.Accept()
		if err != nil { continue }
		go handle(c)
	}
}

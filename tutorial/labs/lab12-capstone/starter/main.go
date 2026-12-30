package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"sync"
)

type pluginRequest struct {
	Version string          `json:"version"`
	Op      string          `json:"op"`
	Content json.RawMessage `json:"content"`
}

type pluginResponse struct {
	Reject       bool   `json:"reject"`
	RejectReason string `json:"reject_reason,omitempty"`
	Unchange     bool   `json:"unchange"`
	Content      any    `json:"content,omitempty"`
}

type userInfo struct {
	User  string            `json:"user"`
	Metas map[string]string `json:"metas"`
	RunID string            `json:"run_id"`
}

type newProxyContent struct {
	User      userInfo          `json:"user"`
	ProxyName string            `json:"proxy_name"`
	ProxyType string            `json:"proxy_type"`
	Metas     map[string]string `json:"metas"`
}

type closeProxyContent struct {
	User      userInfo `json:"user"`
	ProxyName string   `json:"proxy_name"`
}

type newUserConnContent struct {
	User       userInfo `json:"user"`
	ProxyName  string   `json:"proxy_name"`
	ProxyType  string   `json:"proxy_type"`
	RemoteAddr string   `json:"remote_addr"`
}

// quotaStore 保存每个用户的代理配额与连接计数骨架。
type quotaStore struct {
	mu      sync.Mutex
	proxies map[string]map[string]struct{} // user -> set(proxy_name)
	// TODO: 增加按 user 或 metas["plan"] 的限流器（例如令牌桶或固定窗口计数器）
}

func newQuotaStore() *quotaStore {
	return &quotaStore{
		proxies: make(map[string]map[string]struct{}),
	}
}

func (s *quotaStore) checkAndTrackProxy(c newProxyContent) (bool, string) {
	s.mu.Lock()
	defer s.mu.Unlock()

	plan := c.User.Metas["plan"]
	if plan == "" {
		plan = "free"
	}
	user := c.User.User
	if user == "" {
		user = "default"
	}
	if s.proxies[user] == nil {
		s.proxies[user] = make(map[string]struct{})
	}

	// TODO: 根据 plan 读取最大代理数量（例如 free=1, pro=10），超出时返回 (false, "quota exceeded ...")
	_ = plan
	s.proxies[user][c.ProxyName] = struct{}{}
	return true, ""
}

func (s *quotaStore) releaseProxy(c closeProxyContent) {
	s.mu.Lock()
	defer s.mu.Unlock()

	user := c.User.User
	if user == "" {
		user = "default"
	}
	// TODO: 释放该代理占用的配额；若用户集合为空，删除 key 防止内存泄漏
	delete(s.proxies[user], c.ProxyName)
}

func (s *quotaStore) checkConnRate(c newUserConnContent) (bool, string) {
	// TODO: 根据 c.User.Metas["plan"] 执行每秒连接数限流，超限时返回 (false, "rate limit exceeded")
	return true, ""
}

func main() {
	addr := flag.String("addr", "127.0.0.1:21201", "HTTP listen address")
	flag.Parse()

	store := newQuotaStore()
	log.SetOutput(os.Stdout)

	mux := http.NewServeMux()
	mux.HandleFunc("/handler", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		var req pluginRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, fmt.Sprintf("decode request: %v", err), http.StatusBadRequest)
			return
		}
		reqid := r.Header.Get("X-Frp-Reqid")

		var resp pluginResponse
		switch req.Op {
		case "Login":
			// TODO: 校验 metas["plan"] 是否在允许集合内（如 free / pro）
			log.Printf("[Login] reqid=%s -> ALLOW (starter)", reqid)
			resp = pluginResponse{Unchange: true}
		case "NewProxy":
			var c newProxyContent
			if err := json.Unmarshal(req.Content, &c); err != nil {
				resp = pluginResponse{Reject: true, RejectReason: "invalid NewProxy payload"}
				break
			}
			ok, reason := store.checkAndTrackProxy(c)
			if !ok {
				log.Printf("[NewProxy] reqid=%s user=%q proxy=%s -> REJECT: %s", reqid, c.User.User, c.ProxyName, reason)
				resp = pluginResponse{Reject: true, RejectReason: reason}
				break
			}
			log.Printf("[NewProxy] reqid=%s user=%q plan=%q proxy=%s -> ALLOW (starter)", reqid, c.User.User, c.User.Metas["plan"], c.ProxyName)
			resp = pluginResponse{Unchange: true}
		case "CloseProxy":
			var c closeProxyContent
			if err := json.Unmarshal(req.Content, &c); err == nil {
				store.releaseProxy(c)
				log.Printf("[CloseProxy] reqid=%s user=%q proxy=%s -> RELEASED", reqid, c.User.User, c.ProxyName)
			}
			resp = pluginResponse{Unchange: true}
		case "NewUserConn":
			var c newUserConnContent
			if err := json.Unmarshal(req.Content, &c); err != nil {
				resp = pluginResponse{Reject: true, RejectReason: "invalid NewUserConn payload"}
				break
			}
			ok, reason := store.checkConnRate(c)
			if !ok {
				log.Printf("[NewUserConn] reqid=%s user=%q proxy=%s -> REJECT: %s", reqid, c.User.User, c.ProxyName, reason)
				resp = pluginResponse{Reject: true, RejectReason: reason}
				break
			}
			log.Printf("[NewUserConn] reqid=%s user=%q proxy=%s remote=%s -> ALLOW (starter)", reqid, c.User.User, c.ProxyName, c.RemoteAddr)
			resp = pluginResponse{Unchange: true}
		default:
			resp = pluginResponse{Unchange: true}
		}

		w.Header().Set("Content-Type", "application/json")
		if err := json.NewEncoder(w).Encode(resp); err != nil {
			log.Printf("[reqid=%s] encode response error: %v", reqid, err)
		}
	})

	log.Printf("lab12 starter plugin listening on %s", *addr)
	if err := http.ListenAndServe(*addr, mux); err != nil {
		log.Fatalf("server error: %v", err)
	}
}

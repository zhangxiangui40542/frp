package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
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

type loginContent struct {
	User          string            `json:"user"`
	Hostname      string            `json:"hostname"`
	ClientAddress string            `json:"client_address"`
	Metas         map[string]string `json:"metas"`
}

type newUserConnContent struct {
	User       userInfo `json:"user"`
	ProxyName  string   `json:"proxy_name"`
	ProxyType  string   `json:"proxy_type"`
	RemoteAddr string   `json:"remote_addr"`
}

func main() {
	addr := flag.String("addr", "127.0.0.1:20901", "HTTP listen address")
	allowUsersFlag := flag.String("allow-users", "alice,bob", "comma-separated user whitelist")
	minPort := flag.Int("min-port", 10000, "minimum allowed remote_port for tcp/udp proxies")
	flag.Parse()

	allowUsers := make(map[string]bool)
	for _, u := range strings.Split(*allowUsersFlag, ",") {
		u = strings.TrimSpace(u)
		if u != "" {
			allowUsers[u] = true
		}
	}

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
			resp = handleLogin(reqid, req.Content, allowUsers)
		case "NewProxy":
			resp = handleNewProxy(reqid, req.Content, *minPort)
		case "NewUserConn":
			resp = handleNewUserConn(reqid, req.Content)
		default:
			log.Printf("[reqid=%s] op=%s ignored (unchange=true)", reqid, req.Op)
			resp = pluginResponse{Unchange: true}
		}

		w.Header().Set("Content-Type", "application/json")
		if err := json.NewEncoder(w).Encode(resp); err != nil {
			log.Printf("[reqid=%s] encode response error: %v", reqid, err)
		}
	})

	logger := log.New(os.Stdout, "", log.LstdFlags)
	log.SetOutput(os.Stdout)
	logger.Printf("lab09 plugin listening on %s (allow_users=%v, min_port=%d)", *addr, *allowUsersFlag, *minPort)
	if err := http.ListenAndServe(*addr, mux); err != nil {
		logger.Fatalf("server error: %v", err)
	}
}

func handleLogin(reqid string, raw json.RawMessage, allowUsers map[string]bool) pluginResponse {
	var c loginContent
	if err := json.Unmarshal(raw, &c); err != nil {
		return pluginResponse{Reject: true, RejectReason: "invalid Login payload"}
	}
	if !allowUsers[c.User] {
		log.Printf("[Login] reqid=%s user=%q addr=%s -> REJECT (not in whitelist)", reqid, c.User, c.ClientAddress)
		return pluginResponse{
			Reject:       true,
			RejectReason: fmt.Sprintf("user %q is not in whitelist", c.User),
		}
	}
	log.Printf("[Login] reqid=%s user=%q addr=%s -> ALLOW", reqid, c.User, c.ClientAddress)
	return pluginResponse{Unchange: true}
}

func handleNewProxy(reqid string, raw json.RawMessage, minPort int) pluginResponse {
	// 使用 map[string]any 解码再回写，可以完整保留未知字段（如 annotations、custom_domains 等）
	var content map[string]any
	if err := json.Unmarshal(raw, &content); err != nil {
		return pluginResponse{Reject: true, RejectReason: "invalid NewProxy payload"}
	}

	proxyName, _ := content["proxy_name"].(string)
	proxyType, _ := content["proxy_type"].(string)
	if proxyType == "tcp" || proxyType == "udp" {
		if rp, ok := content["remote_port"].(float64); ok && int(rp) < minPort {
			log.Printf("[NewProxy] reqid=%s proxy=%s type=%s remote_port=%d -> REJECT (< %d)", reqid, proxyName, proxyType, int(rp), minPort)
			return pluginResponse{
				Reject:       true,
				RejectReason: fmt.Sprintf("remotePort must be >= %d, got %d", minPort, int(rp)),
			}
		}
	}

	metas, ok := content["metas"].(map[string]any)
	if !ok || metas == nil {
		metas = make(map[string]any)
	}
	metas["approved_by"] = "lab09"
	content["metas"] = metas

	log.Printf("[NewProxy] reqid=%s proxy=%s type=%s -> ALLOW (injected metas.approved_by=lab09)", reqid, proxyName, proxyType)
	return pluginResponse{
		Reject:   false,
		Unchange: false,
		Content:  content,
	}
}

func handleNewUserConn(reqid string, raw json.RawMessage) pluginResponse {
	var c newUserConnContent
	if err := json.Unmarshal(raw, &c); err != nil {
		return pluginResponse{Reject: true, RejectReason: "invalid NewUserConn payload"}
	}
	log.Printf("[NewUserConn] reqid=%s user=%q proxy=%s type=%s remote_addr=%s",
		reqid, c.User.User, c.ProxyName, c.ProxyType, c.RemoteAddr)
	return pluginResponse{Unchange: true}
}

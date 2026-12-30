// decode 解析 Lab07 中 socat -v -x 输出的 .run/wire.log（仅使用 Go 标准库）。
// 用法：
//   go run ./decode .run/wire.log         # 自动识别是否有 yamux 帧头
//   go run ./decode -yamux=false .run/wire.log
package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"flag"
	"fmt"
	"os"
	"sort"
	"strings"
)

const magicV2 = "FRP\x00\x02\r\n"

var v1TypeNames = map[byte]string{
	'o': "Login",
	'1': "LoginResp",
	'p': "NewProxy",
	'2': "NewProxyResp",
	'c': "CloseProxy",
	'w': "NewWorkConn",
	'r': "ReqWorkConn",
	's': "StartWorkConn",
	'v': "NewVisitorConn",
	'3': "NewVisitorConnResp",
	'h': "Ping",
	'4': "Pong",
	'u': "UDPPacket",
	'i': "NatHoleVisitor",
	'n': "NatHoleClient",
	'm': "NatHoleResp",
	'5': "NatHoleSid",
	'6': "NatHoleReport",
}

var v2TypeNames = map[uint16]string{
	1:  "Login",
	2:  "LoginResp",
	3:  "NewProxy",
	4:  "NewProxyResp",
	5:  "CloseProxy",
	6:  "NewWorkConn",
	7:  "ReqWorkConn",
	8:  "StartWorkConn",
	9:  "NewVisitorConn",
	10: "NewVisitorConnResp",
	11: "Ping",
	12: "Pong",
	13: "UDPPacket",
	14: "NatHoleVisitor",
	15: "NatHoleClient",
	16: "NatHoleResp",
	17: "NatHoleSid",
	18: "NatHoleReport",
	19: "UDPPacketBinary",
}

var yamuxTypeNames = map[uint8]string{
	0: "Data",
	1: "WindowUpdate",
	2: "Ping",
	3: "GoAway",
}

var v2FrameTypeNames = map[uint16]string{
	1:  "ClientHello",
	2:  "ServerHello",
	16: "Message",
}

func main() {
	yamuxMode := flag.String("yamux", "auto", "是否按 yamux 多路复用帧解包: auto | true | false")
	flag.Parse()
	if flag.NArg() != 1 {
		fmt.Fprintf(os.Stderr, "用法: go run ./decode [-yamux=auto|true|false] <wire.log>\n")
		os.Exit(2)
	}

	c2s, s2c, err := parseSocatHex(flag.Arg(0))
	if err != nil {
		fmt.Fprintf(os.Stderr, "解析失败: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("总字节数: client->server=%d, server->client=%d\n", len(c2s), len(s2c))

	useYamux := *yamuxMode == "true"
	if *yamuxMode == "auto" {
		useYamux = looksLikeYamux(c2s)
	}

	if useYamux {
		fmt.Println("检测到 yamux 帧头，按 stream 拆分后解析：")
		cStreams := parseYamux("C->S", c2s)
		sStreams := parseYamux("S->C", s2c)
		idSet := map[uint32]bool{}
		for id := range cStreams {
			idSet[id] = true
		}
		for id := range sStreams {
			idSet[id] = true
		}
		var ids []uint32
		for id := range idSet {
			ids = append(ids, id)
		}
		sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
		for _, id := range ids {
			fmt.Printf("\n=== Stream %d ===\n", id)
			dumpFRP("C->S", cStreams[id])
			dumpFRP("S->C", sStreams[id])
		}
		return
	}

	fmt.Println("按裸 TCP 流解析（非 yamux；若存在多条并发连接，socat -x 输出可能交错）：")
	dumpFRP("C->S", c2s)
	dumpFRP("S->C", s2c)
}

func parseSocatHex(path string) (c2s, s2c []byte, err error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	defer f.Close()

	var curDir byte
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "> ") && strings.Contains(line, " length=") {
			curDir = '>'
			continue
		}
		if strings.HasPrefix(line, "< ") && strings.Contains(line, " length=") {
			curDir = '<'
			continue
		}
		if line == "--" {
			curDir = 0
			continue
		}
		if curDir == 0 || !strings.HasPrefix(line, " ") {
			continue
		}
		// socat -x 每行格式：前导空格 + 最多 16 个两字符十六进制字节 + 空白 + ASCII 预览
		trimmed := strings.TrimLeft(line, " ")
		fields := strings.Fields(trimmed)
		var chunk []byte
		for i, tok := range fields {
			if i >= 16 || len(tok) != 2 {
				break
			}
			b, decErr := hex.DecodeString(tok)
			if decErr != nil {
				break
			}
			chunk = append(chunk, b[0])
		}
		if curDir == '>' {
			c2s = append(c2s, chunk...)
		} else if curDir == '<' {
			s2c = append(s2c, chunk...)
		}
	}
	return c2s, s2c, sc.Err()
}

func looksLikeYamux(data []byte) bool {
	if len(data) < 12 {
		return false
	}
	return data[0] == 0 && data[1] <= 3 && binary.BigEndian.Uint32(data[8:12]) < 1<<20
}

func parseYamux(dir string, data []byte) map[uint32][]byte {
	streams := make(map[uint32][]byte)
	pos := 0
	for pos+12 <= len(data) {
		ver := data[pos]
		typ := data[pos+1]
		flags := binary.BigEndian.Uint16(data[pos+2 : pos+4])
		sid := binary.BigEndian.Uint32(data[pos+4 : pos+8])
		length := binary.BigEndian.Uint32(data[pos+8 : pos+12])
		if ver != 0 || typ > 3 {
			fmt.Printf("[%s] 偏移 %d 处非 yamux 帧头 (ver=%d type=%d)，停止解包\n", dir, pos, ver, typ)
			break
		}
		pos += 12
		tName := yamuxTypeNames[typ]
		if typ == 0 {
			end := pos + int(length)
			if end > len(data) {
				fmt.Printf("[%s] yamux Data stream=%d flags=%s len=%d (日志截断，剩 %d 字节)\n",
					dir, sid, formatYamuxFlags(flags), length, len(data)-pos)
				streams[sid] = append(streams[sid], data[pos:]...)
				break
			}
			streams[sid] = append(streams[sid], data[pos:end]...)
			pos = end
		} else {
			fmt.Printf("[%s] yamux %-12s stream=%d flags=%s val=%d\n",
				dir, tName, sid, formatYamuxFlags(flags), length)
		}
	}
	return streams
}

func formatYamuxFlags(flags uint16) string {
	var parts []string
	if flags&1 != 0 {
		parts = append(parts, "SYN")
	}
	if flags&2 != 0 {
		parts = append(parts, "ACK")
	}
	if flags&4 != 0 {
		parts = append(parts, "FIN")
	}
	if flags&8 != 0 {
		parts = append(parts, "RST")
	}
	if len(parts) == 0 {
		return "0"
	}
	return strings.Join(parts, "|")
}

func dumpFRP(dir string, data []byte) {
	if len(data) == 0 {
		return
	}
	pos := 0
	if bytes.HasPrefix(data, []byte(magicV2)) {
		fmt.Printf("  [%s] Wire V2 Magic: %q\n", dir, magicV2)
		pos = len(magicV2)
		dumpV2Frames(dir, data[pos:])
		return
	}
	// 如果服务端回包直接以 V2 FrameTypeServerHello(2) 或 FrameTypeMessage(16) 开头（无 Magic）
	if dir == "S->C" && isLikelyV2ServerFrame(data) {
		dumpV2Frames(dir, data)
		return
	}
	dumpV1Frames(dir, data)
}

func isLikelyV2ServerFrame(data []byte) bool {
	if len(data) < 8 {
		return false
	}
	ft := binary.BigEndian.Uint16(data[0:2])
	fl := binary.BigEndian.Uint16(data[2:4])
	ln := binary.BigEndian.Uint32(data[4:8])
	return (ft == 2 || ft == 16) && fl == 0 && int(ln)+8 <= len(data) && ln > 0
}

func dumpV2Frames(dir string, data []byte) {
	pos := 0
	for pos+8 <= len(data) {
		ft := binary.BigEndian.Uint16(data[pos : pos+2])
		flags := binary.BigEndian.Uint16(data[pos+2 : pos+4])
		ln := binary.BigEndian.Uint32(data[pos+4 : pos+8])
		if flags != 0 || ln > 64*1024 || (ft != 1 && ft != 2 && ft != 16) {
			fmt.Printf("  [%s] 后续 %d 字节可能是加密的控制信道(AEAD)或应用数据，hex=%x 预览=%q\n",
				dir, len(data)-pos, data[pos:min(len(data), pos+16)], printable(data[pos:min(len(data), pos+64)]))
			return
		}
		if pos+8+int(ln) > len(data) {
			fmt.Printf("  [%s] V2 帧截断 type=%d len=%d (剩 %d 字节)\n", dir, ft, ln, len(data)-pos-8)
			return
		}
		payload := data[pos+8 : pos+8+int(ln)]
		pos += 8 + int(ln)
		ftName := v2FrameTypeNames[ft]
		if ft == 16 && len(payload) >= 2 {
			msgID := binary.BigEndian.Uint16(payload[:2])
			mName := v2TypeNames[msgID]
			if mName == "" {
				mName = fmt.Sprintf("Unknown(%d)", msgID)
			}
			fmt.Printf("  [%s] V2 Frame=%s(16) Msg=%s(%d) len=%d body=%s\n",
				dir, ftName, mName, msgID, len(payload)-2, printable(payload[2:]))
		} else {
			fmt.Printf("  [%s] V2 Frame=%s(%d) len=%d body=%s\n",
				dir, ftName, ft, ln, printable(payload))
		}
	}
	if pos < len(data) {
		fmt.Printf("  [%s] 剩余 %d 字节: hex=%x\n", dir, len(data)-pos, data[pos:])
	}
}

func dumpV1Frames(dir string, data []byte) {
	pos := 0
	for pos+9 <= len(data) {
		typ := data[pos]
		tName, ok := v1TypeNames[typ]
		ln := int64(binary.BigEndian.Uint64(data[pos+1 : pos+9]))
		if !ok || ln < 0 || ln > 64*1024 || pos+9+int(ln) > len(data) {
			fmt.Printf("  [%s] 后续 %d 字节非明文 v1 帧（可能是 AES-128-CFB 加密的控制消息或转发的应用数据），预览=%q\n",
				dir, len(data)-pos, printable(data[pos:min(len(data), pos+64)]))
			return
		}
		body := data[pos+9 : pos+9+int(ln)]
		pos += 9 + int(ln)
		fmt.Printf("  [%s] V1 Type=%q(%s) len=%d body=%s\n", dir, typ, tName, ln, printable(body))
	}
	if pos < len(data) {
		fmt.Printf("  [%s] 剩余 %d 字节: %q\n", dir, len(data)-pos, printable(data[pos:]))
	}
}

func printable(b []byte) string {
	var sb strings.Builder
	for _, c := range b {
		if c >= 32 && c < 127 {
			sb.WriteByte(c)
		} else {
			sb.WriteByte('.')
		}
	}
	return sb.String()
}

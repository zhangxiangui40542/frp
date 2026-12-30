#!/bin/sh
# 最小 HTTP 响应脚本，供 alpine:3.20 的 busybox nc -lk -e 调用
while IFS= read -r line; do
  line=$(printf '%s' "$line" | tr -d '\r')
  [ -z "$line" ] && break
done

body="hello-from-home-lab05
"
len=$(printf '%s' "$body" | wc -c)
printf 'HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' "$len" "$body"

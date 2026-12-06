# PocketDesk 中继服务镜像：控制服务（control-server）+ 中继（relay-server）两个程序，外加 pocketdesk-relay 管理命令。
# 构建上下文是 relay-server/（要用到 install.sh）：docker build -f docker/Dockerfile .
# 正式镜像由 GitHub Actions 构建（linux/amd64、linux/arm64），推到 ghcr.io/lifedever/pocketdesk-relay
#
# 两个程序是开源项目原样编译的，不改代码；许可原文放在 /usr/share/licenses/pocketdesk-relay/（见 relay-server/README.md 致谢）

ARG GO_VERSION=1.27.4

FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine AS build
ARG TARGETOS
ARG TARGETARCH
# 版本和 install.sh 里的 HEADSCALE_VERSION、DERPER_VERSION 一致（中继程序和 PocketDesk 两端用的网络库同一个版本）
ARG CONTROL_VERSION=0.29.8
ARG RELAY_VERSION=1.104.5
ENV CGO_ENABLED=0 GOFLAGS=-trimpath GOPROXY=https://proxy.golang.org,https://goproxy.cn,direct
RUN set -eux; \
    mkdir -p /out/licenses; \
    GOOS=$TARGETOS GOARCH=$TARGETARCH go install -ldflags="-s -w" github.com/juanfont/headscale/cmd/headscale@v${CONTROL_VERSION}; \
    GOOS=$TARGETOS GOARCH=$TARGETARCH go install -ldflags="-s -w" tailscale.com/cmd/derper@v${RELAY_VERSION}; \
    cp "$(find /go/bin -type f -name headscale)" /out/control-server; \
    cp "$(find /go/bin -type f -name derper)" /out/relay-server; \
    cp /go/pkg/mod/github.com/juanfont/headscale@v${CONTROL_VERSION}/LICENSE /out/licenses/control-server.LICENSE; \
    cp /go/pkg/mod/tailscale.com@v${RELAY_VERSION}/LICENSE /out/licenses/relay-server.LICENSE

FROM alpine:3
# bash（管理命令）、curl（检测公网 IP、查控制服务）、openssl（自签证书）、qrencode（二维码）、jq（设备列表）、
# tini（1 号进程）、su-exec（程序以普通用户运行）、iproute2（列网卡地址）、GNU sed（日志过滤逐行输出）
RUN apk add --no-cache bash curl openssl libqrencode-tools jq tini su-exec iproute2 sed ca-certificates \
 && addgroup -S pocketdesk-relay && adduser -S -D -H -G pocketdesk-relay -h /data -s /sbin/nologin pocketdesk-relay
COPY --from=build /out/control-server /out/relay-server /opt/pocketdesk-relay/bin/
COPY --from=build /out/licenses/ /usr/share/licenses/pocketdesk-relay/
COPY install.sh /opt/pocketdesk-relay/lib/relay.sh
COPY docker/relay.sh /usr/local/bin/pocketdesk-relay
RUN chmod 755 /usr/local/bin/pocketdesk-relay

ARG VERSION=dev
LABEL org.opencontainers.image.title="PocketDesk Relay" \
      org.opencontainers.image.description="PocketDesk 中继服务：手机和电脑不在同一个局域网时经它连接" \
      org.opencontainers.image.url="https://www.lifedever.com/PocketDesk/relay/" \
      org.opencontainers.image.source="https://github.com/lifedever/PocketDesk" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}"

VOLUME /data
ENTRYPOINT ["/sbin/tini", "--", "pocketdesk-relay"]
CMD ["run"]

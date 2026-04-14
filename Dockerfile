FROM golang:1.26.2 AS build
RUN go install github.com/elek/stbb@latest

FROM debian:trixie-slim
COPY --from=build /go/bin/stbb /usr/local/bin/stbb
ENTRYPOINT ["/usr/local/bin/stbb"]

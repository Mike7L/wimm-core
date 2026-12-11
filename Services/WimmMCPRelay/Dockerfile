FROM golang:1.25-alpine AS build

WORKDIR /src
COPY go.mod ./
COPY *.go ./

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/wimm-mcp-relay .

FROM gcr.io/distroless/static-debian12:nonroot

COPY --from=build /out/wimm-mcp-relay /wimm-mcp-relay

EXPOSE 8080
ENTRYPOINT ["/wimm-mcp-relay"]

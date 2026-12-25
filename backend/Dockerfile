FROM rust:1.91-slim-bookworm AS builder
WORKDIR /app
RUN apt-get update && apt-get install -y pkg-config libssl-dev
COPY backend /app/backend
WORKDIR /app/backend
RUN cargo build --release --locked -p api

FROM debian:bookworm-slim
WORKDIR /app
RUN apt-get update && apt-get install -y ca-certificates curl libssl3 && rm -rf /var/lib/apt/lists/*
COPY --from=builder /app/backend/target/release/api /app/konta-api
EXPOSE 8080
CMD ["/app/konta-api"]

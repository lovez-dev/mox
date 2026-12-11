//! Axum routing, extraction and HTTP serving use the normal framework stack.
use axum::{
    Router,
    body::Bytes,
    extract::Path,
    http::header::CONTENT_TYPE,
    routing::{get, post},
    serve::ListenerExt,
};

async fn plain() -> ([(axum::http::HeaderName, &'static str); 1], &'static str) {
    ([(CONTENT_TYPE, "text/plain")], "Hello, World!")
}

async fn json() -> ([(axum::http::HeaderName, &'static str); 1], &'static str) {
    (
        [(CONTENT_TYPE, "application/json")],
        "{\"message\":\"Hello, World!\"}",
    )
}

async fn parameter(
    Path(id): Path<String>,
) -> ([(axum::http::HeaderName, &'static str); 1], String) {
    ([(CONTENT_TYPE, "text/plain")], id)
}

async fn echo(body: Bytes) -> ([(axum::http::HeaderName, &'static str); 1], Bytes) {
    ([(CONTENT_TYPE, "application/octet-stream")], body)
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let app = Router::new()
        .route("/plain", get(plain))
        .route("/json", get(json))
        .route("/users/{id}", get(parameter))
        .route("/echo", post(echo));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:8080")
        .await
        .unwrap();
    // Match MOX and fasthttp: disable Nagle on every accepted stream.
    let listener = listener.tap_io(|stream| {
        stream.set_nodelay(true).expect("set TCP_NODELAY");
    });
    println!("READY axum");
    axum::serve(listener, app).await.unwrap();
}

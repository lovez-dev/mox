// The normal fasthttp server and published router handle every benchmark request.
package main

import (
	"log"
	"runtime"

	"github.com/fasthttp/router"
	"github.com/valyala/fasthttp"
)

func main() {
	runtime.GOMAXPROCS(1)
	routes := router.New()
	routes.GET("/plain", func(ctx *fasthttp.RequestCtx) {
		ctx.SetContentType("text/plain")
		ctx.SetBodyString("Hello, World!")
	})
	routes.GET("/json", func(ctx *fasthttp.RequestCtx) {
		ctx.SetContentType("application/json")
		ctx.SetBodyString(`{"message":"Hello, World!"}`)
	})
	routes.GET("/users/{id}", func(ctx *fasthttp.RequestCtx) {
		ctx.SetContentType("text/plain")
		ctx.SetBodyString(ctx.UserValue("id").(string))
	})
	routes.POST("/echo", func(ctx *fasthttp.RequestCtx) {
		ctx.SetContentType("application/octet-stream")
		ctx.SetBody(ctx.PostBody())
	})
	server := &fasthttp.Server{
		Handler:            routes.Handler,
		// Match axum's benchmark setup; production timeout defaults are not changed.
		ReadTimeout:        0,
		WriteTimeout:       0,
		IdleTimeout:        0,
		MaxRequestBodySize: 4 * 1024 * 1024,
	}
	log.Fatal(server.ListenAndServe("127.0.0.1:8080"))
}

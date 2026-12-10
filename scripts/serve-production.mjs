import { createReadStream } from "node:fs"
import { stat } from "node:fs/promises"
import { createServer } from "node:http"
import path from "node:path"
import { fileURLToPath } from "node:url"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../dist")
const port = Number(process.env.PORT ?? 5000)
const host = process.env.HOST ?? "0.0.0.0"
const contentTypes = new Map([
  [".css", "text/css; charset=utf-8"],
  [".html", "text/html; charset=utf-8"],
  [".ico", "image/x-icon"],
  [".jpg", "image/jpeg"],
  [".jpeg", "image/jpeg"],
  [".js", "text/javascript; charset=utf-8"],
  [".json", "application/json; charset=utf-8"],
  [".png", "image/png"],
  [".svg", "image/svg+xml"],
  [".txt", "text/plain; charset=utf-8"],
  [".webmanifest", "application/manifest+json"],
  [".webp", "image/webp"],
  [".woff2", "font/woff2"],
  [".xml", "application/xml; charset=utf-8"],
])

const server = createServer(async (req, res) => {
  if (req.method !== "GET" && req.method !== "HEAD") {
    res.writeHead(405, { Allow: "GET, HEAD" }).end()
    return
  }

  let pathname
  try {
    pathname = decodeURIComponent(new URL(req.url ?? "/", "http://localhost").pathname)
  } catch {
    res.writeHead(400).end("Bad request")
    return
  }

  const filePath = path.resolve(root, pathname === "/" ? "index.html" : `.${pathname}`)
  if (filePath !== root && !filePath.startsWith(`${root}${path.sep}`)) {
    res.writeHead(403).end("Forbidden")
    return
  }

  let target = filePath
  try {
    const file = await stat(target)
    if (!file.isFile()) {
      res.writeHead(404).end("Not found")
      return
    }
  } catch (error) {
    if (error.code !== "ENOENT" && error.code !== "ENOTDIR") {
      console.error("Could not read frontend file:", error)
      res.writeHead(500).end("Internal server error")
      return
    }
    if (path.extname(pathname)) {
      res.writeHead(404).end("Not found")
      return
    }
    target = path.join(root, "index.html")
    try {
      await stat(target)
    } catch (fallbackError) {
      console.error("Production frontend build is unavailable:", fallbackError)
      res.writeHead(500).end("Internal server error")
      return
    }
  }

  res.setHeader("X-Content-Type-Options", "nosniff")
  res.setHeader("Referrer-Policy", "no-referrer")
  res.setHeader(
    "Cache-Control",
    ["index.html", "sw.js"].includes(path.basename(target))
      ? "no-cache"
      : "public, max-age=3600"
  )
  res.setHeader(
    "Content-Type",
    contentTypes.get(path.extname(target)) ?? "application/octet-stream"
  )

  if (req.method === "HEAD") {
    res.writeHead(200).end()
    return
  }

  createReadStream(target).on("error", () => {
    if (!res.headersSent) res.writeHead(500)
    res.end("Internal server error")
  }).pipe(res)
})

server.listen(port, host, () => {
  console.log(`Production frontend listening on http://${host}:${port}`)
})

for (const signal of ["SIGINT", "SIGTERM"]) {
  process.on(signal, () => server.close(() => process.exit(0)))
}

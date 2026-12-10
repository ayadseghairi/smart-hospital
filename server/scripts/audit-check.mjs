#!/usr/bin/env node
/**
 * audit-check.mjs
 *
 * Reads `npm audit --omit=dev --json` from stdin and exits 1 if any
 * any high/critical advisories are found.
 *
 * Usage (from CI):
 *   npm audit --omit=dev --json | node scripts/audit-check.mjs
 *
 */

const chunks = []
process.stdin.on("data", (c) => chunks.push(c))
process.stdin.on("end", () => {
  let report
  try {
    report = JSON.parse(chunks.join(""))
  } catch {
    console.error("audit-check: failed to parse npm audit JSON")
    process.exit(1)
  }

  const failing = Object.values(report.vulnerabilities ?? {}).filter((v) =>
    ["high", "critical"].includes(v.severity),
  )

  if (failing.length > 0) {
    console.error(
      `\n✖ ${failing.length} high/critical vulnerabilit${failing.length === 1 ? "y" : "ies"}:\n`,
    )
    for (const v of failing) {
      const advisories = v.via
        .filter((x) => typeof x === "object")
        .map((x) => `${x.source} (${x.url})`)
        .join(", ")
      console.error(`  ${v.severity.toUpperCase()}  ${v.name}: ${advisories}`)
    }
    console.error("")
    process.exit(1)
  }

  console.log("✔ Audit passed.")
  process.exit(0)
})

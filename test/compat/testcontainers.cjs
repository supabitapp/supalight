const assert = require("node:assert/strict")
const { execFileSync } = require("node:child_process")
const { GenericContainer, Wait } = require("testcontainers")

async function main() {
  const marker = "from the container"
  const server = await new GenericContainer(process.argv[2])
    .withCopyContentToContainer([{ content: marker, target: "/tmp/index.html" }])
    .withCommand(["python", "-m", "http.server", "8080", "--directory", "/tmp"])
    .withExposedPorts(8080)
    .withWaitStrategy(Wait.forHttp("/", 8080))
    .start()
  const response = await fetch(`http://${server.getHost()}:${server.getMappedPort(8080)}/`)
  assert.equal(await response.text(), marker)
  const id = server.getId()
  assert.equal(execFileSync("docker", ["inspect", "-f", "{{.State.Running}}", id], { encoding: "utf8" }).trim(), "true")
  console.log(id)
}

main().catch(error => {
  console.error(error)
  process.exit(1)
})

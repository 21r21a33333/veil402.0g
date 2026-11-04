# How the four images are built in CI.
#
# One file so the shared work is shared: the three Rust binaries come out of a
# single cargo-chef stage, and bake resolves that graph once however many
# targets are asked for. Building them as separate invocations would compile
# the same dependency tree three times.
#
#   docker buildx bake rust          # just the binaries
#   docker buildx bake --push        # everything, to the registry

# ECR rather than a public registry: the host pulls with the role it already
# carries and the workflow pushes with the one it is handed, so no password
# for either lives anywhere.
variable "REGISTRY" { default = "954903081032.dkr.ecr.eu-west-1.amazonaws.com" }
variable "TAG" { default = "latest" }
variable "SHA" { default = "" }
variable "VITE_PLAYGROUND_URL" { default = "" }

# Only what the host runs. It is amd64, and a second architecture would double
# the build for nothing.
variable "PLATFORMS" { default = ["linux/amd64"] }

group "default" { targets = ["daemon", "gateway", "relay", "console"] }

# What a change under crates/ or prover/ rebuilds.
group "rust" { targets = ["daemon", "gateway", "relay"] }

# What a change under web/ rebuilds.
group "web" { targets = ["console"] }

function "tags" {
  params = [name]
  result = SHA == ""
    ? ["${REGISTRY}/veil402-${name}:${TAG}"]
    : ["${REGISTRY}/veil402-${name}:${TAG}", "${REGISTRY}/veil402-${name}:${SHA}"]
}

target "_common" {
  context    = "."
  dockerfile = "Dockerfile"
  platforms  = PLATFORMS
}

# A cache ref per target rather than one shared between them. Targets export
# in parallel, and a single ref would have them overwriting each other's
# manifest — the last to finish wins and the rest are lost.
#
# image-manifest and oci-mediatypes are not optional here: ECR rejects
# buildkit's default cache manifest, and the export fails at the very end of
# an otherwise good build.
function "cache" {
  params = [name]
  result = {
    from = ["type=registry,ref=${REGISTRY}/veil402-cache:${name}"]
    to   = ["type=registry,ref=${REGISTRY}/veil402-cache:${name},mode=max,image-manifest=true,oci-mediatypes=true"]
  }
}

target "daemon" {
  inherits   = ["_common"]
  target     = "daemon"
  tags       = tags("daemon")
  cache-from = cache("daemon").from
  cache-to   = cache("daemon").to
}

target "gateway" {
  inherits   = ["_common"]
  target     = "gateway"
  tags       = tags("gateway")
  cache-from = cache("gateway").from
  cache-to   = cache("gateway").to
}

target "relay" {
  inherits   = ["_common"]
  target     = "relay"
  tags       = tags("relay")
  cache-from = cache("relay").from
  cache-to   = cache("relay").to
}

target "console" {
  inherits   = ["_common"]
  target     = "console"
  tags       = tags("console")
  args       = { VITE_PLAYGROUND_URL = VITE_PLAYGROUND_URL }
  cache-from = cache("console").from
  cache-to   = cache("console").to
}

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

group "default" { targets = ["daemon", "gateway", "relay", "console", "agent"] }

# Built apart from the rest: its image is measured, so it is only ever made
# deliberately and on a host that can sign it.
group "enclave" { targets = ["enclave"] }

# What a change under crates/ or prover/ rebuilds.
group "rust" { targets = ["daemon", "gateway", "relay"] }

# What a change under web/ rebuilds.
group "web" { targets = ["console"] }

# One line: a newline before the ? ends the expression and HCL then wants a
# new argument where the branch is.
function "tags" {
  params = [name]
  result = SHA == "" ? ["${REGISTRY}/veil402-${name}:${TAG}"] : ["${REGISTRY}/veil402-${name}:${TAG}", "${REGISTRY}/veil402-${name}:${SHA}"]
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
function "cache_from" {
  params = [name]
  result = ["type=registry,ref=${REGISTRY}/veil402-cache:${name}"]
}

function "cache_to" {
  params = [name]
  result = ["type=registry,ref=${REGISTRY}/veil402-cache:${name},mode=max,image-manifest=true,oci-mediatypes=true"]
}

target "daemon" {
  inherits   = ["_common"]
  target     = "daemon"
  tags       = tags("daemon")
  cache-from = cache_from("daemon")
  cache-to   = cache_to("daemon")
}

target "gateway" {
  inherits   = ["_common"]
  target     = "gateway"
  tags       = tags("gateway")
  cache-from = cache_from("gateway")
  cache-to   = cache_to("gateway")
}

target "relay" {
  inherits   = ["_common"]
  target     = "relay"
  tags       = tags("relay")
  cache-from = cache_from("relay")
  cache-to   = cache_to("relay")
}

target "enclave" {
  inherits   = ["_common"]
  target     = "enclave"
  tags       = tags("enclave")
  cache-from = cache_from("enclave")
  cache-to   = cache_to("enclave")
}

target "agent" {
  inherits   = ["_common"]
  target     = "agent"
  tags       = tags("agent")
  cache-from = cache_from("agent")
  cache-to   = cache_to("agent")
}

target "console" {
  inherits   = ["_common"]
  target     = "console"
  tags       = tags("console")
  args       = { VITE_PLAYGROUND_URL = VITE_PLAYGROUND_URL }
  cache-from = cache_from("console")
  cache-to   = cache_to("console")
}

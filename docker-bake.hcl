variable "REGISTRY" {
  default = "337903911763.dkr.ecr.us-east-2.amazonaws.com"
}

variable "TAG" {
  default = ""
}

group "default" {
  targets = ["app"]
}

target "app" {
  context    = "."
  dockerfile = "Dockerfile"
  platforms  = ["linux/arm64"]
  tags       = ["${REGISTRY}/reactor:${TAG}"]
}

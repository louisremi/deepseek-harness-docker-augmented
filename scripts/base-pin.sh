# shellcheck shell=bash
# Single source of truth for reading a base image pin out of the Dockerfile,
# sourced by static-check.sh and smoke.sh. It finds the Dockerfile next to
# itself, so it does not depend on the caller's working directory.
#
#   base_pin DEFAULT                                 docker.io/runzhliu/deepseek-harness:0.2.3-alpha.3-r1@sha256:…
#   base_tag_of docker.io/…:0.2.3-alpha.3-r1@sha256:…  0.2.3-alpha.3-r1
#   base_dsh_version_of 0.2.3-alpha.3-r1-bwrap.1       0.2.3-alpha.3

base_pin() {  # base_pin <DEFAULT|BWRAP|UNGOOGLED>; prints the whole reference
  sed -n "s/^ARG BASE_$1=//p" "$(dirname "${BASH_SOURCE[0]}")/../Dockerfile" | head -n1
}

base_tag_of() {  # base_tag_of <reference>; prints the tag, e.g. <X>-r1-bwrap.1
  sed -n 's/^[^:]*:\([^@]*\)@sha256:.*/\1/p' <<<"$1"
}

base_dsh_version_of() {  # base_dsh_version_of <tag>; prints the dsh version, e.g. <X>
  sed -E 's/-r[0-9]+(-[a-z]+\.[0-9]+)?$//' <<<"$1"
}

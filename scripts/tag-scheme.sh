# shellcheck shell=bash
# Single source of truth for the published image name, tag suffix and
# variants, sourced by next-tag.sh, release-plan.sh and smoke.sh.
#
# Each publish pushes one immutable tag per variant, all sharing one counter N:
#   default     <X-rN>-augmented.<N>                        (the release name)
#   bwrap       <X-rN>-bwrap.<B>-augmented.<N>
#   ungoogled   <X-rN>-ungoogled.<U>-augmented.<N>
#   superagent  <X-rN>-bwrap.<B>-superagent-augmented.<N>
# i.e. <upstream tag of the variant's base><VARIANT_INFIX>-<suffix>.<N>, where
# the base is ARG BASE_<VARIANT_BASE[variant]> in the Dockerfile, plus one
# moving tag per variant.
# Renaming the scheme? Change it here, then the docs and IMAGE in ci.yml
# (static-check.sh checks that ci.yml agrees with IMAGE_REPO and VARIANTS).
# shellcheck disable=SC2034 # used by the scripts that source this file
IMAGE_REPO=louisremi/deepseek-harness-augmented
TAG_SUFFIX=augmented
VARIANTS=(default bwrap ungoogled superagent)
declare -A MOVING_TAGS=([default]=latest [bwrap]=bwrap [ungoogled]=ungoogled [superagent]=superagent)
# Which upstream base (ARG BASE_<X>) each variant is built FROM.
declare -A VARIANT_BASE=([default]=default [bwrap]=bwrap [ungoogled]=ungoogled [superagent]=bwrap)
# Inserted between the base's upstream tag and -<suffix>.<N>; empty for a
# variant that is its base plus our additions.
declare -A VARIANT_INFIX=([default]='' [bwrap]='' [ungoogled]='' [superagent]=-superagent)

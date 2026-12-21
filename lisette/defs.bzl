"""Bazel rules for Lisette. See README.md."""

load("//lisette/private:providers.bzl", _LisInfo = "LisInfo")
load("//lisette/private:rules.bzl", _lis_binary = "lis_binary", _lis_library = "lis_library")

LisInfo = _LisInfo
lis_library = _lis_library
lis_binary = _lis_binary

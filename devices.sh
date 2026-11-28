#!/bin/bash
# Prints one JSON line describing the audio devices Audio Presets can pick:
#   {"sinks":[...],"sources":[...],"defaultSink":"...","defaultSource":"..."}
# Each device is {index,name,description,available}. Monitor sources are left
# out: they are the echo of an output, never a microphone.
# pactl translates headers and availability; parse them in the C locale.
set -o pipefail
export LC_ALL=C

sinks=$(timeout 2 pactl -f json list sinks 2>/dev/null) || sinks='[]'
sources=$(timeout 2 pactl -f json list sources 2>/dev/null) || sources='[]'
default_sink=$(timeout 2 pactl get-default-sink 2>/dev/null)
default_source=$(timeout 2 pactl get-default-source 2>/dev/null)

jq -nc \
  --argjson sinks "${sinks:-[]}" \
  --argjson sources "${sources:-[]}" \
  --arg ds "$default_sink" \
  --arg dr "$default_source" '
  def dev: {
    index,
    name,
    description: (.description // .properties."device.description" // .name),
    available: ((.ports | length == 0) or ([.ports[]? | .availability != "not available"] | any))
  };
  {
    sinks: [$sinks[] | dev],
    sources: [$sources[] | select(.properties."device.class" != "monitor" and (.name | endswith(".monitor") | not)) | dev],
    defaultSink: $ds,
    defaultSource: $dr
  }'

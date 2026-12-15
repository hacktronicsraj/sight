#!/bin/sh
# Logitech Pebble K380s: its own fn key never reaches macOS (handled in the keyboard),
# so make its RIGHT OPTION a real fn key. Then Wispr Flow's fn push-to-talk and
# Dr Watson's fn + control work on it like on the Mac keyboard. Re-applied every
# minute because macOS drops the mapping when the keyboard reconnects.
exec /usr/bin/hidutil property --matching '{"VendorID":0x46d,"ProductID":0xb377}' \
  --set '{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":0x7000000E6,"HIDKeyboardModifierMappingDst":0xFF00000003}]}' >/dev/null

#!/bin/sh
# Stands in for `claude -p --input-format stream-json ...` in
# ClaudeCodeSessionTests. The first argument picks the behaviour; the real
# claude flags are not passed to it.
mode="$1"
case "$mode" in
  echo)
    while read -r line; do
      echo '{"type":"system","subtype":"init"}'
      echo '{"type":"stream_event","event":{"type":"message_start"}}'
      echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"« Attention"}}}'
      echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"x"}}}'
      echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":", une filiale…"}}}'
      echo '{"type":"assistant","message":{}}'
      echo '{"type":"result","subtype":"success","is_error":false,"result":"« Attention, une filiale…"}'
    done
    ;;
  slow)
    while read -r line; do
      echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"a"}}}'
      sleep 0.5
      echo '{"type":"result","is_error":false}'
    done
    ;;
  stall)
    # One delta, then never a result: a wedged turn.
    read -r line
    echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"a"}}}'
    cat > /dev/null
    ;;
  die)
    read -r line
    exit 1
    ;;
  login)
    while read -r line; do
      echo '{"type":"result","subtype":"success","is_error":true,"result":"Invalid API key · Please run /login"}'
    done
    ;;
  path)
    read -r line
    printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"%s"}}}\n' "$PATH"
    echo '{"type":"result","is_error":false}'
    cat > /dev/null
    ;;
  args)
    shift
    read -r line
    printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"%s"}}}\n' "$(echo "$*" | tr '"' "'")"
    echo '{"type":"result","is_error":false}'
    cat > /dev/null
    ;;
esac

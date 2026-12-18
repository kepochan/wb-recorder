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
  control)
    # Scripted stdio control protocol. $2 is a file that receives every stdin
    # line, for the test to read. The user message's content picks the turn:
    #   "tool"      a tool_use block starts, then a can_use_tool request
    #               (req-1, Read); once answered, text "done" and a result;
    #   "toolhold"  the same request, but an answer ends nothing;
    #   "hold"      text "a", then silence;
    #   "stray"     text "ok" and a result, then a request (req-2) after it;
    #   anything    text "ok" and a result.
    # An interrupt is answered, then the turn ends with error_during_execution.
    log="$2"
    : > "$log"
    awaiting=""
    while IFS= read -r line; do
      printf '%s\n' "$line" >> "$log"
      case "$line" in
        *'"subtype":"initialize"'*)
          id=$(printf '%s' "$line" | sed 's/.*"request_id":"\([^"]*\)".*/\1/')
          printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$id"
          ;;
        *'"subtype":"interrupt"'*)
          id=$(printf '%s' "$line" | sed 's/.*"request_id":"\([^"]*\)".*/\1/')
          printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s"}}\n' "$id"
          echo '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"None"}'
          awaiting=""
          ;;
        *'"type":"control_response"'*)
          if [ "$awaiting" = "answer" ]; then
            echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"done"}}}'
            echo '{"type":"result","subtype":"success","is_error":false,"result":"done"}'
          fi
          awaiting=""
          ;;
        *'"content":"tool"'*|*'"content":"toolhold"'*)
          case "$line" in *'"content":"tool"'*) awaiting="answer" ;; *) awaiting="hold" ;; esac
          echo '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"Read","input":{}}}}'
          echo '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Read","input":{"file_path":"/tmp/x.swift"},"tool_use_id":"toolu_1","permission_suggestions":[]}}'
          ;;
        *'"content":"stray"'*)
          # A turn that ends, then a request with no turn in flight.
          echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"ok"}}}'
          echo '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
          echo '{"type":"control_request","request_id":"req-2","request":{"subtype":"can_use_tool","tool_name":"Grep","input":{"pattern":"x"}}}'
          ;;
        *'"content":"hold"'*)
          echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"a"}}}'
          ;;
        *)
          echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"ok"}}}'
          echo '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
          ;;
      esac
    done
    ;;
esac

#!/bin/sh
# Stands in for Assistant/voxtral_worker.py in VoxtralTranscriberTests: same
# line protocol, no model. The first argument picks the behaviour.
case "$1" in
  echo)
    echo '{"type":"ready"}'
    echo '{"type":"text","audio_time":0.5,"text":" incub"}'
    echo '{"type":"text","audio_time":0.6,"text":"ateur"}'
    cat > /dev/null
    ;;
  ready)
    # Long enough for the driver to report loading before ready.
    sleep 0.3
    echo '{"type":"ready"}'
    cat > /dev/null
    ;;
  fail)
    echo '{"type":"error","message":"no model at /nowhere"}'
    exit 1
    ;;
  count)
    # Reports how many bytes of PCM arrived once stdin closes.
    echo '{"type":"ready"}'
    bytes=$(wc -c | tr -d ' ')
    echo "{\"type\":\"text\",\"audio_time\":0,\"text\":\"$bytes\"}"
    ;;
esac

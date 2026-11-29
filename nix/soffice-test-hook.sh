preCheckHooks+=(sofficeStart)
postCheckHooks+=(sofficeStop)

sofficeStart() {
  echo 'starting soffice'
  @soffice@ &>"$NIX_BUILD_TOP/soffice.log" &
  sofficePid=$!
  trap sofficeStop EXIT
  for _ in $(seq 1 60); do
    if (exec 3<>/dev/tcp/127.0.0.1/2002) 2>/dev/null; then
      exec 3>&-
      return 0
    fi
    if ! kill -0 "$sofficePid" 2>/dev/null; then
      echo 'soffice exited before listening' >&2
      cat "$NIX_BUILD_TOP/soffice.log" >&2
      return 1
    fi
    sleep 1
  done
  echo 'soffice did not start in time' >&2
  cat "$NIX_BUILD_TOP/soffice.log" >&2
  return 1
}

sofficeStop() {
  if [ -n "${sofficePid:-}" ]; then
    echo 'stopping soffice'
    kill "$sofficePid" 2>/dev/null || true
    wait "$sofficePid" 2>/dev/null || true
    sofficePid=""
  fi
}

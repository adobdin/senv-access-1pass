# k8s-op.sh — bash-версия (работает и в bash 3.2 из macOS, и в bash 4/5 из Homebrew)
# Подключение: добавьте в ~/.bashrc строку
#   source ~/.k8s-op.sh
# Нужны: op, jq, fzf, kubectl

unalias k kctx kns ctx 2>/dev/null

# ---------------------------------------------------------------------------
# Префикс в приглашении (PS1)
# Работает и тогда, когда PROMPT_COMMAND каждый раз пересобирает PS1:
# наш хук добавляется в конец PROMPT_COMMAND и ставит/снимает префикс.
# ---------------------------------------------------------------------------
_k_update_ps1() {
  local prefix="" safe=""

  if [[ -n "$KUBE_ITEM_TITLE" ]]; then
    safe="${KUBE_ITEM_TITLE//\\/\\\\}"
    safe="${safe//\$/\\\$}"
    prefix="$safe - "
  fi

  # снять ранее добавленный префикс, если PS1 не пересобирался
  if [[ -n "$_K_APPLIED_PREFIX" && "$PS1" == "$_K_APPLIED_PREFIX"* ]]; then
    PS1="${PS1#"$_K_APPLIED_PREFIX"}"
  fi

  PS1="${prefix}${PS1}"
  _K_APPLIED_PREFIX="$prefix"
}

case "$PROMPT_COMMAND" in
  *_k_update_ps1*) ;;
  *)
    PROMPT_COMMAND="${PROMPT_COMMAND%;}"
    PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND; }_k_update_ps1"
    ;;
esac

# ---------------------------------------------------------------------------
# Kubernetes
# ---------------------------------------------------------------------------
_k_require_selection() {
  if [[ -z "$KUBE_ITEM_ID" || -z "$KUBE_VAULT_NAME" ]]; then
    printf "Error: No kubeconfig selected. Run 'k-select' first.\n" >&2
    return 1
  fi
}

_k_fetch_raw_config() {
  _k_require_selection || return 1

  local raw_data=""
  local file_id=""

  raw_data=$(op read "op://$KUBE_VAULT_NAME/$KUBE_ITEM_ID/k8s config" 2>/dev/null)
  [[ -z "$raw_data" ]] && raw_data=$(op read "op://$KUBE_VAULT_NAME/$KUBE_ITEM_ID/text" 2>/dev/null)

  if [[ -z "$raw_data" ]]; then
    file_id=$(
      op item get "$KUBE_ITEM_ID" --format json |
      jq -r '.files[0].id // empty'
    )
    [[ -n "$file_id" ]] && raw_data=$(op read "op://$KUBE_VAULT_NAME/$KUBE_ITEM_ID/$file_id" 2>/dev/null)
  fi

  if [[ -z "$raw_data" ]]; then
    printf "Error: Data not found in fields (k8s config, text) or files.\n" >&2
    return 1
  fi

  printf "%s" "$raw_data"
}

_k_with_temp_config() {
  _k_require_selection || return 1

  local tmp rc
  tmp=$(mktemp) || return 1
  chmod 600 "$tmp" 2>/dev/null || true

  _k_fetch_raw_config > "$tmp"
  rc=$?

  if [[ $rc -ne 0 ]]; then
    rm -f "$tmp"
    return $rc
  fi

  KUBECONFIG="$tmp" "$@"
  rc=$?

  rm -f "$tmp"
  return $rc
}

_k_collect_kubectl_args() {
  REPLY_ARGS=()

  if [[ -n "$KUBE_CONTEXT_NAME" ]]; then
    REPLY_ARGS+=(--context "$KUBE_CONTEXT_NAME")
  fi

  if [[ -n "$KUBE_NAMESPACE" ]]; then
    case " $* " in
      *" -n "*|*" --namespace "*|*" -A "*|*" --all-namespaces "*)
        ;;
      *)
        REPLY_ARGS+=(-n "$KUBE_NAMESPACE")
        ;;
    esac
  fi
}

k-select() {
  local selection item_id

  selection=$(
    op item list --tags k8s-config --format json |
    jq -r '.[] | [.id, .title, .vault.name, (.tags|join(","))] | @tsv' |
    sort -k2 |
    fzf --delimiter=$'\t' --with-nth=2,3,4 --tabstop=30 --reverse --inline-info
  )

  [[ -z "$selection" ]] && return 1

  item_id=$(printf "%s\n" "$selection" | cut -f1)

  export KUBE_ITEM_ID="$item_id"
  export KUBE_ITEM_TITLE="$(printf "%s\n" "$selection" | cut -f2)"
  export KUBE_VAULT_NAME="$(printf "%s\n" "$selection" | cut -f3)"

  unset KUBE_CONTEXT_NAME
  unset KUBE_NAMESPACE

  printf "Selected kubeconfig: %s\n" "$KUBE_ITEM_TITLE"
}

k() {
  _k_require_selection || return 1

  local -a final_args
  _k_collect_kubectl_args "$@"
  final_args=("${REPLY_ARGS[@]}" "$@")

  _k_with_temp_config command kubectl "${final_args[@]}"
}

ctx() {
  _k_require_selection || return 1

  local current target

  current=$(
    _k_with_temp_config kubectl config current-context 2>/dev/null
  )

  target=$(
    _k_with_temp_config kubectl config get-contexts -o name |
    awk -v cur="$current" '
      BEGIN { if (cur != "") print cur }
      !seen[$0]++
    ' |
    fzf \
      --reverse \
      --header "Select Cluster Context (current: $current)" \
      --height 80%
  )

  if [[ -n "$target" ]]; then
    export KUBE_CONTEXT_NAME="$target"
    printf "Context selected: %s\n" "$target"
  fi
}

kns() {
  _k_require_selection || return 1

  local current_ns target_ns
  current_ns="${KUBE_NAMESPACE:-default}"

  target_ns=$(
    k get ns -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null |
    fzf \
      --reverse \
      --header "Select Namespace (current: $current_ns)" \
      --height 80%
  )

  if [[ -n "$target_ns" ]]; then
    export KUBE_NAMESPACE="$target_ns"
    printf "Namespace selected: %s\n" "$target_ns"
  fi
}

kctx() {
  if [[ $# -eq 0 ]]; then
    ctx
    return $?
  fi

  export KUBE_CONTEXT_NAME="$1"
  printf "Context selected: %s\n" "$KUBE_CONTEXT_NAME"
}

k-logout() {
  unset KUBE_ITEM_ID
  unset KUBE_ITEM_TITLE
  unset KUBE_VAULT_NAME
  unset KUBE_CONTEXT_NAME
  unset KUBE_NAMESPACE

  # префикс в приглашении снимется на следующем приглашении (_k_update_ps1)

  op signout >/dev/null 2>&1
  printf "Logged out and selection cleared.\n"
}

# ---------------------------------------------------------------------------
# SSH
# ---------------------------------------------------------------------------
ssh-select() {
  local selection item_id item_title vault_id tmp_key rc

  selection="$(
    op item list --tags ssh-key --format json |
    jq -r '.[] | [.id, .title, .vault.id, .vault.name, (.tags | join(","))] | @tsv' |
    sort -k2 |
    fzf --delimiter=$'\t' --with-nth=2,4,5 --tabstop=30 --reverse --inline-info
  )"

  [[ -z "$selection" ]] && return 1

  item_id="$(printf '%s\n' "$selection" | cut -f1)"
  item_title="$(printf '%s\n' "$selection" | cut -f2)"
  vault_id="$(printf '%s\n' "$selection" | cut -f3)"

  echo "Adding key: $item_title"

  tmp_key="$(mktemp)" || return 1
  chmod 600 "$tmp_key"

  op item get "$item_id" --vault "$vault_id" --reveal --format json |
    jq -r '
      first(
        .. | objects
        | select(
            (.id? == "private_key") or
            (.label? == "private key") or
            (.label? == "Private key")
          )
        | .value
      ) // empty
    ' |
    tr -d '\r' > "$tmp_key"

  if [[ ! -s "$tmp_key" ]]; then
    echo "Error: private key not found" >&2
    rm -f "$tmp_key"
    return 1
  fi

  ssh-add -t 1h "$tmp_key"
  rc=$?

  # удаляем файл с ключом сразу, а не при закрытии терминала
  rm -f "$tmp_key"
  return $rc
}


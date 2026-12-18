#!/usr/bin/bash

# Barg - Bash Argument Parser
# ===========================
# Provides argument parsing functionality with:
# - Short and long flags (-f/--flag)
# - Required and optional arguments
# - Argument type validation (string, int, float)
# - Subcommand support
# - Help message generation
# - Dynamic shell completions
# - Argument collections (arrays)
# - Default values
# - Error handling with customizable messages

# Check if this script is being executed as the main script
if ! (return &> /dev/null); then
  printf "\x1b[38;05;9mERR: This script is not made to run as a normal script\x1b[0m\n" >&2
  exit 1
fi

declare -Ag __barg_opts=(
  [argv_zero]="${0##*/}"          # Program name (from $0)
  [summary]=''                    # Short tool description
  [on_error]=''                   # Function to call on failure
  [epilog_lines]=''               # Array name for footer/examples
  [spare_args_var]=''             # Variable name to store leftovers ([+*]? prefix)
  [subcommand_required]=false     # Require the second-level command
  [allow_empty_values]=false      # Allow "" for required parameters
  [show_defaults]=false           # Show default values in help
  [help_enabled]=false            # Enable help message generation
  [help_short]='h'                # Help flag short name
  [help_long]='help'              # Help flag long name
  [help_desc]='Show this message' # Help flag description
  [completion_enabled]=true       # Enable dynamic completions
  [quiet_exit]=false              # Suppress console output
  [use_stderr]=true               # Use stderr for output/errors
)
declare -Ag __barg_palette=(
  [acc]='\x1b[38;5;50m'
  [cmd]='\x1b[38;5;230m'
  [req]='\x1b[38;5;203m'
  [err]='\x1b[38;5;9m'
  [str]='\x1b[38;5;2m'
  [any]='\x1b[38;5;3m'
)
declare -Ag __barg_subcommands=()

function barg::unload {
  local __all_names_to_k=()
  compgen -A function -V __all_names_to_k barg::
  unset -f "${__all_names_to_k[@]}" \
    __print_flag_line \
    __barg_make_optstr

  compgen -A variable -V __all_names_to_k __barg
  unset -v "${__all_names_to_k[@]}"
}

function barg::nucompletion_adapter {
  local colors=(
    xterm_violet         # for subcommands
    xterm_lightsteelblue # for optional params
    xterm_hotpinka       # for required params
    xterm_plum2          # for set value
  )
  local s='' res=() o="${IFS}"
  while IFS=$'\t\n' read -r value color desc; do
    value="${value@Q}"            # escape string
    value="${value/#\$/}"         # remove leading $ (if found)
    value="${value:1:-1}"         # remove '...' quotes added
    value="${value//\'\\\'\'/\'}" # remove '\'' no need to escape
    value="${value//\"/\\\"}"     # escape "
    desc="${desc@Q}"
    desc="${desc/#\$/}"
    desc="${desc:1:-1}"
    desc="${desc//\'\\\'\'/\'}"
    desc="${desc//\"/\\\"}"
    printf -v s '{"value":"%s ", "display": "%s", "description": "%s", "style": {"fg": "%s"}}' \
      "${value}" "${value}" "${desc}" "${colors[color]}"
    res+=("${s}")
  done
  IFS=',' s="${res[*]}"
  IFS="${o}"
  printf '[%s]' "${s}"
}

function barg::var_exists {
  declare -p "${1}" &> /dev/null
}

function barg::is_in_arr {
  local item="${1}"
  shift
  for el in "${@}"; do
    [[ "${el}" == "${item}" ]] && return 0
  done
  return 1
}

function barg::normalize_args {
  local i=0
  while ((i < ${#argv[@]})); do
    [[ "${argv[i]}" == '--' ]] && break
    # is flag-like, and is short or long, single char will get removed if not here
    if
      [[ "${argv[i]}" != -* ]] \
        || ((${#argv[i]} == 2)) \
        || [[ "${argv[i]}" == --* ]] \
        || [[ "${argv[i]}" == '-' ]]
    then
      ((i++))
      continue
    fi
    if [[ "${argv[i]}" =~ ^-[A-Za-z][0-9_\.]*$ ]]; then # only -t2 (argument and numeric value)
      argv=(
        "${argv[@]:0:i}"           # All before joint argument
        "${argv[i]:0:2}"           # the short argument key
        "${argv[i]:2:${#argv[i]}}" # The content of the argument
        "${argv[@]:(i + 1)}"       # All after joint argument
      )
    else
      argv[i]="${argv[i]:1}"
      local -a __slices__=()
      for ((j = 0; j < ${#argv[i]}; j++)); do
        __slices__+=("-${argv[i]:j:1}")
      done
      if ((${#__slices__[@]} > 0)); then
        argv=(
          "${argv[@]:0:i}"     # All before joint argument
          "${__slices__[@]}"   # All individual argument
          "${argv[@]:(i + 1)}" # All after joint argument
        )
      fi
      unset __slices__
    fi
    ((i++))
  done
}

function barg::validate_numeric {
  local value="${1}"
  local type="${2}"
  local option_sig="${3:-}"

  local regex=""
  local detail=""

  case "${type}" in
    'num')
      regex="${__num_regex__}"
      detail="expected a number"
      ;;
    'int')
      regex="${__int_regex__}"
      detail="expected an integer"
      ;;
    'float')
      regex="${__flt_regex__}"
      detail="expected a float"
      ;;
  esac

  if ! [[ "${value}" =~ ${regex} ]]; then
    local message="invalid value '${value}'"
    [[ -n "${option_sig}" ]] && message+=" for '${option_sig}'"
    barg::usage_line
    barg::help_hint
    barg::runtime_error "${message}" "${detail}" "" \
      "${__barg_usage_line}" "${__barg_help_hint}"
  fi
}

function barg::param_set {
  local param_sign="${1}"   # short/long :type | short/long [...] | {...}
  local set_var_name="${2}" # VARIABLE (variable name)
  local def_value="${3}"    # Variable default value
  local param_type="${4}"   # Variable value type
  local param_flags="${5}"
  local original_type="${param_type}"
  local is_vec_list=false
  local is_required=false
  ((${#param_flags} == 2)) && is_required=true && is_vec_list=true
  [[ "${param_flags}" == 's' ]] && is_vec_list=true
  [[ "${param_flags}" == '!' ]] && is_required=true

  ! ${is_vec_list} && barg::var_exists "${set_var_name}" && return 0

  local check_valid_item=false
  if [[ "${param_type}" == 'switch' ]]; then
    local switch_items="${__barg_additional_val[0]}"
    local name="${__barg_additional_names[0]}"
    local STR="${switch_items}"
    local the_found_flag=""
    local the_found_sig=""
    __barg_additional_val=("${__barg_additional_val[@]:1}")
    __barg_additional_names=("${__barg_additional_names[@]:1}")
    while [[ "${STR}" =~ ${__obj_regex__} ]]; do
      local short="${BASH_REMATCH[2]}"
      local long="${BASH_REMATCH[3]}"
      local value="${BASH_REMATCH[5]:-${BASH_REMATCH[7]}}"

      if [[ -n "${short}" ]]; then
        short="-${short:0:-1}"
        long="--${long}"
      else
        ((${#long} > 1)) && long="--${long}" || {
          short="-${long}"
          long=''
        }
      fi

      local matched_flag=""
      if barg::is_in_arr "${short}" "${!BARG_ARGV_TABLE[@]}"; then
        matched_flag="${short}"
      elif barg::is_in_arr "${long}" "${!BARG_ARGV_TABLE[@]}"; then
        matched_flag="${long}"
      fi

      if [[ -n "${matched_flag}" ]]; then
        barg::option_signature "${short}" "${long}" "flag"
        local sig="${__barg_option_sig}"
        if [[ -n "${the_found_flag}" ]]; then
          barg::runtime_error "'${the_found_sig}' cannot be used with '${sig}'"
        fi
        declare -g "${set_var_name}=${value}"
        BARG_TAKEN_ARGS+=("$((BARG_ARGV_TABLE["${matched_flag}"] - 1))")
        the_found_flag="${matched_flag}"
        the_found_sig="${sig}"
      fi
      STR="${STR/#"${BASH_REMATCH[0]}"/}"
    done

    if [[ -n "${the_found_flag}" ]]; then
      BARG_ARGV_TABLE["${set_var_name}"]="${the_found_flag}"
      unset "BARG_ARGV_TABLE[${the_found_flag}]"
      return
    fi

    if ${is_required}; then
      local -a member_lines=()
      local member_count=0
      local STR2="${switch_items}"
      while [[ "${STR2}" =~ ${__obj_regex__} ]]; do
        local s="${BASH_REMATCH[2]}"
        local l="${BASH_REMATCH[3]}"
        local d="${BASH_REMATCH[12]:-${BASH_REMATCH[14]}}"
        if [[ -n "${s}" ]]; then
          s="-${s:0:-1}"
          l="--${l}"
        else
          ((${#l} > 1)) && l="--${l}" || {
            s="-${l}"
            l=''
          }
        fi
        barg::option_signature "${s}" "${l}" "flag"
        member_lines+=("${__barg_option_sig}" "${d}")
        ((member_count++))
        STR2="${STR2/#"${BASH_REMATCH[0]}"/}"
      done

      local members=""
      local j=0
      if ((member_count > 6)); then
        for ((j = 0; j < ${#member_lines[@]}; j += 2)); do
          members+="${member_lines[j]}"$'\n'
        done
      else
        for ((j = 0; j < ${#member_lines[@]}; j += 2)); do
          printf -v line '%-17s %s' "${member_lines[j]}" "${member_lines[j + 1]}"
          members+="${line}"$'\n'
        done
      fi
      members="${members%$'\n'}"
      barg::usage_line
      barg::help_hint
      barg::runtime_error "one of the '${name:-switch}' options is required" \
        "${members}" "" "${__barg_usage_line}" "${__barg_help_hint}"
    fi
    declare -g "${set_var_name}=${def_value:-0}"
    return
  fi

  if [[ "${param_type}" == 'set' ]]; then
    check_valid_item=true
    param_type='str' # so to skip type validation
    local STR="${__barg_additional_val[0]}"
    __barg_additional_val=("${__barg_additional_val[@]:1}")
    __barg_additional_names=("${__barg_additional_names[@]:1}")
    local __valid_items__=()
    while [[ "${STR}" =~ ${__lst_regex__} ]]; do
      local value="${BASH_REMATCH[2]:-${BASH_REMATCH[4]}}"
      __valid_items__+=("${value}")
      STR="${STR/#"${BASH_REMATCH[0]}"/}"
    done
  fi
  unset STR

  local __short__=""
  local __long__=""
  local signat=""

  if [[ "${param_sign}" == ?'/'* ]]; then
    __short__="-${param_sign%/*}"
    __long__="--${param_sign#*/}"
    signat="{acc}${__short__}{r}/{acc}${__long__}{r}"
  else
    ((${#param_sign} > 1)) && __long__="--${param_sign}" || __short__="-${param_sign}"
    signat="{acc}${__long__:-${__short__}}{r}"
  fi
  barg::option_signature "${__short__}" "${__long__}" "${original_type}"
  local option_sig="${__barg_option_sig}"

  # Check if it was found in command line and set its
  # form for the key of the args table, otherwise set default
  if [[ -n "${BARG_ARGV_TABLE["${__short__:- }"]}" ]]; then
    local the_found_flag="${__short__}"
  elif [[ -n "${BARG_ARGV_TABLE["${__long__:- }"]}" ]]; then
    local the_found_flag="${__long__}"
  else
    if ${is_required}; then
      barg::usage_line
      barg::help_hint
      barg::runtime_error "the following required option was not provided:" \
        "${option_sig}" "" "${__barg_usage_line}" "${__barg_help_hint}"
    fi
    if [[ "${param_type}" == "flag" ]]; then
      case "${def_value}" in
        'true' | 'false') declare -g "${set_var_name}=${def_value}" ;;
        *) declare -g "${set_var_name}=false" ;;
      esac
    elif ${is_vec_list}; then
      declare -ag "${set_var_name}=()"
    else
      declare -g "${set_var_name}=${def_value}"
    fi
    return 0
  fi

  # it's supposed to not be found to set default value here
  BARG_ARGV_TABLE["${set_var_name}"]="${the_found_flag}"

  # take last value as valid
  local current_value_index="${BARG_ARGV_TABLE[${the_found_flag}]##*\ }"

  local _added_indexes=()
  if ! ${is_vec_list}; then
    local value="${argv[current_value_index]}"
    case "${param_type}" in
      'flag')
        case "${def_value}" in
          'true') declare -g "${set_var_name}=false" ;;
          *) declare -g "${set_var_name}=true" ;;
        esac
        BARG_TAKEN_ARGS+=("$((current_value_index - 1))")
        ;;
      *)
        if ((current_value_index >= ${#argv[@]})); then
          barg::runtime_error "a value is required for '${option_sig}' but none was supplied"
        fi
        if [[ "${param_type}" == 'str' ]]; then
          declare -g "${set_var_name}=${value}"
        else
          barg::validate_numeric "${value}" "${param_type}" "${option_sig}"
          declare -g "${set_var_name}=${value//_/}"
        fi
        BARG_TAKEN_ARGS+=("$((current_value_index - 1))" "${current_value_index}")
        ;;
    esac
  else
    IFS=' ' read -ra _any_value_index <<< "${BARG_ARGV_TABLE["${__short__}"]} ${BARG_ARGV_TABLE["${__long__}"]}"
    for index in "${_any_value_index[@]}"; do
      if ((index >= ${#argv[@]})); then
        barg::runtime_error "a value is required for '${option_sig}' but none was supplied"
      fi
      local value="${argv[index]}"
      [[ -z "${value}" ]] && continue
      if [[ "${param_type}" == 'str' ]]; then
        local -n ref="${set_var_name}"
        ref+=("${value}")
      else
        barg::validate_numeric "${value}" "${param_type}" "${option_sig}"
        local -n ref="${set_var_name}"
        ref+=("${value//_/}")
      fi
      BARG_TAKEN_ARGS+=("$((index - 1))")
    done
    BARG_TAKEN_ARGS+=("${_any_value_index[@]}")
    unset _any_value_index
  fi

  unset "BARG_ARGV_TABLE[${the_found_flag}]"

  if ! barg::var_exists "${set_var_name}" && ${is_required}; then
    barg::usage_line
    barg::help_hint
    barg::runtime_error "the following required option was not provided:" \
      "${option_sig}" "" "${__barg_usage_line}" "${__barg_help_hint}"
  fi

  if [[ "${__barg_opts[allow_empty_values]}" != 'true' ]] \
    && ${is_required} \
    && [[ -z "${!set_var_name}" ]]; then
    barg::usage_line
    barg::help_hint
    barg::runtime_error "invalid value '' for '${option_sig}'" \
      "expected a non-empty value" "" "${__barg_usage_line}" "${__barg_help_hint}"
  fi

  ! barg::var_exists "${set_var_name}" || ! ${check_valid_item} && return
  barg::is_in_arr "${!set_var_name}" "${__valid_items__[@]}" && return

  local items=""
  local j=0
  for ((j = 0; j < ${#__valid_items__[@]}; j++)); do
    ((j > 0)) && items+=", "
    items+="${__valid_items__[j]}"
  done
  barg::usage_line
  barg::help_hint
  barg::runtime_error "invalid value '${!set_var_name}' for '${option_sig}'" \
    "expected one of: ${items}" "" "${__barg_usage_line}" "${__barg_help_hint}"
}

function barg::colorize {
  declare -n string="${1}"
  string="${string//\{r\}/$'\x1b[0m'}"
  local res=""
  while [[ "${string}" =~ \{([a-z_]+)\} ]]; do
    res="${__barg_palette[${BASH_REMATCH[1]}]:-${BASH_REMATCH[0]}}"
    string="${string//"${BASH_REMATCH[0]}"/"${res}"}"
  done
}

# barg::exit_msg <error type> <error desc>
function barg::exit_msg {
  local error_type="${1}"
  local error_desc="${2}"

  local onerrcb="${__barg_opts[on_error]}"
  if [[ -n "${onerrcb}" ]]; then
    "${onerrcb}" "${error_type}" "${error_desc}" && return || exit ${?}
  fi

  local toerror="${__barg_opts[use_stderr]}"
  local be_quiet="${__barg_opts[quiet_exit]}"
  local prognam="${__barg_opts[argv_zero]}"

  local _err_msg="{err}ERROR: ${prognam} -> ${error_type}...{r} ${error_desc}"
  barg::colorize _err_msg

  if [[ "${be_quiet}" != 'true' ]]; then
    [[ "${toerror}" == 'true' ]] && printf '%b\n' "${_err_msg}" >&2 \
      || printf '%b\n' "${_err_msg}"
  fi

  exit 1
}

# Levenshtein distance between two strings, stored in __barg_levenshtein
function barg::levenshtein {
  local s="${1}" t="${2}"
  local m=${#s} n=${#t}
  local -a prev=() curr=()
  local i j cost del ins sub min

  for ((j = 0; j <= n; j++)); do prev[j]=$j; done
  for ((i = 1; i <= m; i++)); do
    curr[0]=$i
    for ((j = 1; j <= n; j++)); do
      if [[ "${s:i-1:1}" == "${t:j-1:1}" ]]; then cost=0; else cost=1; fi
      del=$((prev[j] + 1))
      ins=$((curr[j - 1] + 1))
      sub=$((prev[j - 1] + cost))
      min=$del
      ((ins < min)) && min=$ins
      ((sub < min)) && min=$sub
      curr[j]=$min
    done
    prev=("${curr[@]}")
  done
  __barg_levenshtein="${prev[n]}"
}

# Closest candidate to input (prefix or within 2 edits), stored in __barg_closest
function barg::closest {
  local input="${1}"
  shift
  __barg_closest=""
  [[ -z "${input}" ]] && return 1

  local best="" best_dist=999 candidate dist
  for candidate in "${@}"; do
    barg::levenshtein "${input}" "${candidate}"
    dist="${__barg_levenshtein}"
    if [[ "${candidate}" == "${input}"* ]] || ((dist <= 2)); then
      if ((dist < best_dist)); then
        best="${candidate}"
        best_dist="${dist}"
      fi
    fi
  done
  if [[ -n "${best}" ]]; then
    __barg_closest="${best}"
    return 0
  fi
  return 1
}

# Format an option signature as -s, --long <type>, stored in __barg_option_sig
function barg::option_signature {
  local short="${1}" long="${2}" type="${3}"
  local sig=""
  if [[ -n "${short}" && -n "${long}" ]]; then
    sig="${short}, ${long}"
  elif [[ -n "${short}" ]]; then
    sig="${short}"
  elif [[ -n "${long}" ]]; then
    sig="${long}"
  fi
  if [[ -n "${type}" && "${type}" != 'flag' ]]; then
    sig+=" <${type}>"
  fi
  __barg_option_sig="${sig}"
}

# Full command path, e.g. `demo build`, stored in __barg_command_path
function barg::command_path {
  local prognam="${__barg_opts[argv_zero]}"
  if [[ -n "${BARG_SUBCOMMAND}" ]]; then
    __barg_command_path="${prognam} ${BARG_SUBCOMMAND}"
  else
    __barg_command_path="${prognam}"
  fi
}

# Usage line shared by help and runtime errors, stored in __barg_usage_line
function barg::usage_line {
  local prognam="${__barg_opts[argv_zero]}"
  local usage="{cmd}${prognam}{r}"

  if [[ -n "${BARG_SUBCOMMAND}" ]]; then
    usage+=" ${BARG_SUBCOMMAND}"
  elif ((${#__barg_subcommands[@]} > 0)); then
    if [[ "${__barg_opts[subcommand_required]}" == 'true' ]]; then
      usage+=" COMMAND"
    else
      usage+=" [COMMAND]"
    fi
  fi

  # Required switch groups: <-d|-r|-p>
  local -a add_vals=("${__barg_all_additional_val[@]}")
  local i=0 count="${#__signatures[@]}"
  for ((i = 0; i < count; i++)); do
    [[ "${__types[i]}" == 'switch' || "${__types[i]}" == 'set' ]] || continue
    local items="${add_vals[0]}"
    add_vals=("${add_vals[@]:1}")
    [[ "${__types[i]}" == 'switch' ]] || continue
    [[ "${__flags[i]}" == *'!'* ]] || continue

    local -a forms=()
    local STR="${items}"
    while [[ "${STR}" =~ ${__obj_regex__} ]]; do
      local short="${BASH_REMATCH[2]}"
      local long="${BASH_REMATCH[3]}"
      if [[ -n "${short}" ]]; then
        short="-${short%/*}"
        long="--${long}"
      else
        ((${#long} > 1)) && long="--${long}" || {
          short="-${long}"
          long=''
        }
      fi
      if [[ -n "${short}" ]]; then
        forms+=("${short}")
      elif [[ -n "${long}" ]]; then
        forms+=("${long}")
      fi
      STR="${STR/#"${BASH_REMATCH[0]}"/}"
    done
    if ((${#forms[@]} > 0)); then
      local IFS='|'
      usage+=" <${forms[*]}>"
    fi
  done

  local has_options=false
  ((${#__signatures[@]} > 0)) && has_options=true
  [[ "${__barg_opts[help_enabled]}" == 'true' ]] && has_options=true
  ${has_options} && usage+=" [OPTIONS]"

  local spare=""
  if [[ -n "${BARG_SUBCOMMAND}" ]]; then
    [[ -n "${__barg_subcommands["*${BARG_SUBCOMMAND}"]}" ]] && spare=' [...]'
    [[ -n "${__barg_subcommands["+${BARG_SUBCOMMAND}"]}" ]] && spare=' ...'
  else
    if ((${#__barg_subcommands[@]} == 0)) || [[ "${__barg_opts[subcommand_required]}" != 'true' ]]; then
      case "${__barg_opts[spare_args_var]}" in
        '+'*) spare=' ...' ;;
        '*'*) spare=' [...]' ;;
      esac
    fi
  fi
  usage+="${spare}"
  __barg_usage_line="${usage}"
}

# "For more information, try '... --help'." stored in __barg_help_hint
function barg::help_hint {
  __barg_help_hint=""
  [[ "${__barg_opts[help_enabled]}" == 'true' ]] || return 0
  barg::command_path
  __barg_help_hint="For more information, try '${__barg_command_path} --help'."
}

# "For the list of commands, try '... --help'." stored in __barg_commands_hint
function barg::commands_hint {
  __barg_commands_hint=""
  [[ "${__barg_opts[help_enabled]}" == 'true' ]] || return 0
  barg::command_path
  __barg_commands_hint="For the list of commands, try '${__barg_command_path} --help'."
}

# barg::runtime_error <message> [detail] [tip] [usage] [hint]
# Renders a modern style runtime error and exits with code 2.
function barg::runtime_error {
  local message="${1}"
  local detail="${2:-}"
  local tip="${3:-}"
  local usage="${4:-}"
  local hint="${5:-}"

  local onerrcb="${__barg_opts[on_error]}"
  if [[ -n "${onerrcb}" ]]; then
    "${onerrcb}" "${message}" "${detail}" && return || exit ${?}
  fi

  local text="{err}error:{r} ${message}"
  if [[ -n "${detail}" ]]; then
    local line
    while IFS= read -r line; do
      text+=$'\n'"  ${line}"
    done <<< "${detail}"
  fi
  if [[ -n "${tip}" ]]; then
    text+=$'\n'"  {acc}tip:{r} ${tip}"
  fi
  if [[ -n "${usage}" ]]; then
    text+=$'\n\n'"{acc}Usage:{r} ${usage}"
  fi
  if [[ -n "${hint}" ]]; then
    text+=$'\n\n'"${hint}"
  fi

  barg::colorize text

  local toerror="${__barg_opts[use_stderr]}"
  local be_quiet="${__barg_opts[quiet_exit]}"
  if [[ "${be_quiet}" != 'true' ]]; then
    [[ "${toerror}" == 'true' ]] && printf '%b\n' "${text}" >&2 \
      || printf '%b\n' "${text}"
  fi
  exit 2
}

# Render an unexpected-argument error for the current scope.
# Expects `valid_flags` in the caller's scope.
function barg::unknown_flag_error {
  local arg="${1}"
  local tip=""
  if [[ "${arg}" == -* ]]; then
    if barg::closest "${arg}" "${valid_flags[@]}"; then
      tip="a similar argument exists: '${__barg_closest}'"
    fi
  fi
  barg::command_path
  barg::usage_line
  barg::help_hint
  barg::runtime_error "unexpected argument '${arg}' in '${__barg_command_path}'" "" "${tip}" \
    "${__barg_usage_line}" "${__barg_help_hint}"
}

# barg::gen_help_message <params[@]> <types[@]> <descs[@]> <extargs[@]>
function barg::gen_help_message {
  local -n params="${1}"
  local -n types="${2}"
  local -n descs="${3}"
  local -n flags="${4}"

  local clacc="${__barg_palette[acc]}"
  local clcmd="${__barg_palette[cmd]}"
  local clreq="${__barg_palette[req]}"
  local clstr="${__barg_palette[str]}"
  local clany="${__barg_palette[any]}"

  local help_short="${__barg_opts[help_short]}"
  local help_long="${__barg_opts[help_long]}"
  local help_desc="${__barg_opts[help_desc]}"
  local help_short_flag="" help_long_flag=""
  [[ -n "${help_short}" ]] && help_short_flag="-${help_short}"
  [[ -n "${help_long}" ]] && help_long_flag="--${help_long}"

  local prognam="${__barg_opts[argv_zero]}"
  local __all_subcommands=("${!__barg_subcommands[@]}")
  local scmd_str=""
  ((${#__all_subcommands[@]} > 0)) && {
    [[ -n "${BARG_SUBCOMMAND}" ]] && scmd_str=" ${BARG_SUBCOMMAND}" || {
      [[ "${__barg_opts[subcommand_required]}" == true ]] && scmd_str=" COMMAND" || scmd_str=" [COMMAND]"
    }
  }
  local __spare_args_indicator=""
  if [[ -n "${BARG_SUBCOMMAND}" ]]; then
    local desc="${__barg_subcommands["${BARG_SUBCOMMAND}"]:-${__barg_subcommands["*${BARG_SUBCOMMAND}"]:-${__barg_subcommands["+${BARG_SUBCOMMAND}"]}}}"
    [[ -n "${__barg_subcommands["*${BARG_SUBCOMMAND}"]}" ]] && __spare_args_indicator=' [...]'
    [[ -n "${__barg_subcommands["+${BARG_SUBCOMMAND}"]}" ]] && __spare_args_indicator=' ...'
    printf '\x1b[1m%b%s\x1b[0m%s\n\n' "${clacc}" "${prognam}" " ${BARG_SUBCOMMAND}${desc:+: ${desc}}"
  else
    [[ -n "${__barg_opts[summary]}" ]] && printf '\x1b[1m%b%s\x1b[0m: %s\n\n' \
      "${clacc}" "${prognam}" "${__barg_opts[summary]}"
    # A required subcommand means the root never consumes spare args; when
    # subcommands are optional the root can still be invoked without one.
    if ((${#__all_subcommands[@]} == 0)) || [[ "${__barg_opts[subcommand_required]}" != true ]]; then
      case "${__barg_opts[spare_args_var]}" in
        '+'*) __spare_args_indicator=' ...' ;;
        '*'*) __spare_args_indicator=' [...]' ;;
      esac
    fi
  fi

  printf '%bUsage\x1b[0m:\n %b%s\x1b[0m%s [OPTIONS]%s\n\n' \
    "${clacc}" "${clcmd}" "${prognam,,}" "${scmd_str}" "${__spare_args_indicator}"

  if [[ -z "${BARG_SUBCOMMAND}" ]] && ((${#__all_subcommands[@]} > 0)); then
    printf "%bAvailable subcommands\x1b[0m:\n" "${clacc}"
    local -a sub_names=()
    local sub
    for sub in "${__all_subcommands[@]}"; do
      sub_names+=("${sub#[*+]}")
    done
    local -a sorted_subs=()
    local item j
    for item in "${sub_names[@]}"; do
      j=${#sorted_subs[@]}
      sorted_subs+=("${item}")
      while ((j > 0)) && [[ "${sorted_subs[j - 1]}" > "${item}" ]]; do
        sorted_subs[j]="${sorted_subs[j - 1]}"
        ((j--))
      done
      sorted_subs[j]="${item}"
    done
    for sub in "${sorted_subs[@]}"; do
      local key="${sub}"
      [[ -n "${__barg_subcommands["*${sub}"]}" ]] && key="*${sub}"
      [[ -n "${__barg_subcommands["+${sub}"]}" ]] && key="+${sub}"
      printf "  %-16s %s\n" "${sub}" "${__barg_subcommands["${key}"]}"
    done
    printf '\n'
  fi

  # Collect options and switch groups, then sort by long/short/name.
  local -a entry_kind=() entry_sort=() entry_param=() entry_type=() entry_desc=() entry_flags=() entry_default=() entry_name=() entry_items=()
  local count="${#params[@]}"
  local i param type desc
  for ((i = 0; i < count; i++)); do
    param="${params[i]}"
    type="${types[i]}"
    desc="${descs[i]}"
    if [[ -n "${param}" ]]; then
      if [[ "${type}" == 'set' ]]; then
        __barg_additional_val=("${__barg_additional_val[@]:1}")
        __barg_additional_names=("${__barg_additional_names[@]:1}")
      fi
      local sort_key="${param}"
      [[ "${param}" == ?'/'* ]] && sort_key="${param#*/}"
      entry_kind+=("opt")
      entry_sort+=("${sort_key}")
      entry_param+=("${param}")
      entry_type+=("${type}")
      entry_desc+=("${desc}")
      entry_flags+=("${flags[i]}")
      entry_default+=("${__defaults[i]}")
      entry_name+=("")
      entry_items+=("")
    else
      local items="${__barg_additional_val[0]}"
      local name="${__barg_additional_names[0]}"
      __barg_additional_val=("${__barg_additional_val[@]:1}")
      __barg_additional_names=("${__barg_additional_names[@]:1}")
      entry_kind+=("switch")
      entry_sort+=("${name}")
      entry_param+=("")
      entry_type+=("${type}")
      entry_desc+=("${desc}")
      entry_flags+=("${flags[i]}")
      entry_default+=("")
      entry_name+=("${name}")
      entry_items+=("${items}")
    fi
  done

  local -a order=()
  for ((i = 0; i < ${#entry_kind[@]}; i++)); do order+=("${i}"); done
  local -a sorted_order=()
  local idx
  for idx in "${order[@]}"; do
    j=${#sorted_order[@]}
    sorted_order+=("${idx}")
    while ((j > 0)) && [[ "${entry_sort[${sorted_order[j - 1]}]}" > "${entry_sort[${idx}]}" ]]; do
      sorted_order[j]="${sorted_order[j - 1]}"
      ((j--))
    done
    sorted_order[j]="${idx}"
  done

  function __barg_make_optstr {
    local s="${1}" l="${2}"
    if [[ -n "${s}" && -n "${l}" ]]; then
      __barg_optstr="  ${s}, ${l}"
    elif [[ -n "${s}" ]]; then
      __barg_optstr="  ${s}"
    elif [[ -n "${l}" ]]; then
      __barg_optstr="      ${l}"
    else
      __barg_optstr="  "
    fi
  }

  # Compute the flag column width (clamped to 24..26).
  local max_optstr=0
  for idx in "${sorted_order[@]}"; do
    if [[ "${entry_kind[idx]}" == 'opt' ]]; then
      local p="${entry_param[idx]}" s="" l=""
      if [[ "${p}" == ?'/'* ]]; then
        s="-${p%/*}"
        l="--${p#*/}"
      else
        ((${#p} > 1)) && l="--${p}" || s="-${p}"
      fi
      __barg_make_optstr "${s}" "${l}"
      ((${#__barg_optstr} > max_optstr)) && max_optstr=${#__barg_optstr}
    else
      local STR="${entry_items[idx]}"
      while [[ "${STR}" =~ ${__obj_regex__} ]]; do
        local s="${BASH_REMATCH[2]}" l="${BASH_REMATCH[3]}"
        if [[ -n "${s}" ]]; then
          s="-${s:0:-1}"
          l="--${l}"
        else
          ((${#l} > 1)) && l="--${l}" || {
            s="-${l}"
            l=''
          }
        fi
        __barg_make_optstr "${s}" "${l}"
        ((${#__barg_optstr} > max_optstr)) && max_optstr=${#__barg_optstr}
        STR="${STR/#"${BASH_REMATCH[0]}"/}"
      done
    fi
  done
  __barg_make_optstr "${help_short_flag}" "${help_long_flag}"
  ((${#__barg_optstr} > max_optstr)) && max_optstr=${#__barg_optstr}
  local width="${max_optstr}"
  ((width < 24)) && width=24
  ((width > 26)) && width=26

  function __print_flag_line {
    local optstr="${1}" stype="${2}" desc="${3}" is_req="${4}" width="${5}"
    local opt_len=${#optstr}
    local stype_len=${#stype}
    local type_pad=$((11 - stype_len))
    ((type_pad < 0)) && type_pad=0
    if ((opt_len > 26)); then
      printf "%b%s\x1b[0m %b%11s\x1b[0m\n" \
        "${is_req:+${clreq}}" "${optstr}" "${clacc}" "${stype}"
      local indent=$((opt_len + 1 + type_pad))
      printf "%*s%b\x1b[0m\n" "${indent}" "" "${desc}"
    else
      printf "%b%-*s\x1b[0m %b%11s\x1b[0m %b\x1b[0m\n" \
        "${is_req:+${clreq}}" "${width}" "${optstr}" "${clacc}" "${stype}" "${desc}"
    fi
  }

  printf '%bOptions\x1b[0m:\n' "${clacc}"

  for idx in "${sorted_order[@]}"; do
    if [[ "${entry_kind[idx]}" == 'opt' ]]; then
      local param="${entry_param[idx]}"
      local type="${entry_type[idx]}"
      local desc="${entry_desc[idx]}"
      local eflags="${entry_flags[idx]}"
      local default="${entry_default[idx]}"
      local is_req='' is_vec=''
      [[ "${eflags}" == *'!'* ]] && is_req='!'
      [[ "${eflags}" == *'s'* ]] && is_vec='s'
      local short="" long=""
      if [[ "${param}" == ?'/'* ]]; then
        short="-${param%/*}"
        long="--${param#*/}"
      else
        ((${#param} > 1)) && long="--${param}" || short="-${param}"
      fi
      __barg_make_optstr "${short}" "${long}"
      local optstr="${__barg_optstr}"
      local stype="${type}"
      [[ "${type}" == 'set' ]] && stype="*set"
      if [[ "${type}" != "flag" && "${type}" != "switch" ]]; then
        if [[ -n "${is_vec}" ]]; then
          stype="[${stype}]"
        elif [[ -n "${is_req}" ]]; then
          stype="<${stype}>"
        fi
      fi
      if [[ "${__barg_opts[show_defaults]}" == 'true' && "${type}" != "switch" && -z "${is_req}" && -n "${default}" ]]; then
        local default_str="${default}"
        if [[ "${type}" == "str" ]]; then
          ((${#default} > 45)) && default_str="${default_str:0:44}…"
          default_str="${clstr}\"${default_str}\""
        else
          default_str="${clany}${default}"
        fi
        desc="${desc} (${clacc}def\x1b[0m: ${default_str}\x1b[0m)"
      fi
      __print_flag_line "${optstr}" "${stype}" "${desc}" "${is_req}" "${width}"
    else
      local name="${entry_name[idx]}"
      local items="${entry_items[idx]}"
      local group_desc="${entry_desc[idx]}"
      local STR="${items}"
      while [[ "${STR}" =~ ${__obj_regex__} ]]; do
        local s="${BASH_REMATCH[2]}" l="${BASH_REMATCH[3]}"
        local item_desc="${BASH_REMATCH[12]:-${BASH_REMATCH[14]:-${group_desc}}}"
        if [[ -n "${s}" ]]; then
          s="-${s:0:-1}"
          l="--${l}"
        else
          ((${#l} > 1)) && l="--${l}" || {
            s="-${l}"
            l=''
          }
        fi
        __barg_make_optstr "${s}" "${l}"
        local optstr="${__barg_optstr}"
        local stype="*${name:-switch}"
        __print_flag_line "${optstr}" "${stype}" "${item_desc}" "" "${width}"
        STR="${STR/#"${BASH_REMATCH[0]}"/}"
      done
    fi
  done

  __barg_make_optstr "${help_short_flag}" "${help_long_flag}"
  __print_flag_line "${__barg_optstr}" "flag" "${help_desc}" "" "${width}"
  [[ -z "${__barg_opts[epilog_lines]}" || -n "${BARG_SUBCOMMAND}" ]] && return

  declare -n epilogs="${__barg_opts[epilog_lines]}"
  local epilog=''
  IFS=$'\n' epilog="${epilogs[*]}"
  barg::colorize epilog
  printf '\n%b\n' "${epilog}"
}

# barg::dynamic_completion <params[@]> <types[@]> <descs[@]> <extargs[@]>
function barg::dynamic_completion {
  # no need to continue if --help
  ${help_message_generation} && [[ "${__barg_opts[help_enabled]}" == 'true' ]] && return

  local -n params="${1}"
  local -n types="${2}"
  local -n descs="${3}"
  local -n flags="${4}"
  local -n vars="${5}"
  shift 5

  local curr=""
  local total_args="${#argv[@]}"
  ((total_args > 0)) && curr="${argv[-1]}"
  local __all_subcommands=("${!__barg_subcommands[@]}")
  if ((${#__all_subcommands[@]} > 0 && total_args <= 1)); then
    compgen -V subcmds -W "${__all_subcommands[*]#[*+]}" -- "${curr}"

    for c in "${subcmds[@]}"; do
      printf '%s\t0\t%s\n' "${c}" "${__barg_subcommands["${c}"]:-${__barg_subcommands["*${c}"]:-${__barg_subcommands["+${c}"]}}}"
    done

    [[ "${__barg_opts[subcommand_required]}" == 'true' ]] && {
      if [[ "${__barg_opts[help_enabled]}" == 'true' && "${curr}" == '-'* ]]; then
        local desc="${__barg_opts[help_desc]}"
        local hshort="${__barg_opts[help_short]}"
        local hlong="${__barg_opts[help_long]}"
        [[ -n "${hlong}" && "--${hlong}" == "${curr}"* ]] && printf -- "--%s\t1\t%-10s %s\n" "${hlong}" "flag" "${desc}"
        [[ -n "${hshort}" && "-${hshort}" == "${curr}"* ]] && printf -- "-%s\t1\t%-10s %s\n" "${hshort}" "flag" "${desc}"
      fi
      return 0
    }
  fi
  [[ "${__barg_opts[subcommand_required]}" == 'true' && -z "${BARG_SUBCOMMAND}" ]] && return

  ((${#params[@]} == 0)) && return
  local show_def_hint=false
  [[ "${__barg_opts[show_defaults]}" == 'true' ]] && show_def_hint=true

  local long_opts=()
  local short_opts=()
  function __print_flag_line {
    if [[ "${total_args}" != '0' && "${long}" != "${curr}"* ]]; then
      [[ -z "${short}" || "${short}" != "${curr}"* ]] && return
    fi

    [[ -z "${type}" ]] && type="*set"
    [[ -n "${is_vec}" ]] && type="[${type}]"
    local color=1
    [[ -n "${is_req}" ]] && color=2

    if ${show_def_hint} && [[ -n "${__defaults[i]}" && "${type}" != "switch" ]]; then
      local def_v="${__defaults[i]}"
      # For strings, limit to 45 chars and add if needed
      [[ "${type}" == "str" ]] && ((${#def_v} > 45)) && def_v="${def_v:0:44}…"
      desc="${desc} (def: \"${def_v}\")"
    fi

    [[ "${type}" == "switch" ]] && type="${name}"

    [[ -n "${long}" && "--" == "${curr:0:2}"* ]] && {
      printf -v a -- "%s\t%s\t%-10s %s\n" "${long}" "${color}" "${type}" "${desc}"
      long_opts+=("${a}")
    }
    [[ -n "${short}" && "${curr}" != --* ]] && {
      printf -v a -- "%s\t%s\t%-10s %s\n" "${short}" "${color}" "${type}" "${desc}"
      short_opts+=("${a}")
    }
  }

  local param="" short="" long="" \
    type="" desc="" is_req="" is_vec=""

  local should_complete=true
  local count="${#params[@]}"
  local prev=""
  ((total_args > 1)) && prev="${argv[-2]}"
  for ((i = 0; i < count; i++)); do
    param="${params[i]}"
    type="${types[i]}"
    desc="${descs[i]}"
    is_req=''
    is_vec=''
    [[ "${flags[i]}" == *'!'* ]] && is_req='!'
    [[ "${flags[i]}" == *'s'* ]] && is_vec='s'

    short=""
    long=""
    if [[ -n "${param}" ]]; then
      if [[ "${param}" == ?'/'* ]]; then
        short="-${param%/*}"
        long="--${param#*/}"
      else
        ((${#param} > 1)) && long="--${param}" || short="-${param}"
      fi

      local set_items=""
      if [[ "${type}" == 'set' ]]; then
        set_items="${__barg_additional_val[0]}"
        __barg_additional_val=("${__barg_additional_val[@]:1}")
        __barg_additional_names=("${__barg_additional_names[@]:1}")
      fi

      if [[ -n "${prev}" ]] && [[ "${prev}" == "${short}" || "${prev}" == "${long}" ]]; then
        if [[ "${type}" == 'set' ]]; then
          local STR="${set_items}"

          declare -n item_labels="BARG_SET_LABELS_${vars[i]}"
          local j=0
          curr="${curr,,}"
          while [[ "${STR}" =~ ${__lst_regex__} ]]; do
            local value="${BASH_REMATCH[2]:-${BASH_REMATCH[4]}}"
            [[ "${value,,}" == "${curr}"* || "${item_labels[j],,}" == "${curr}"* ]] \
              && printf '%s\t3\t%11s %s\n' "${value}" "*set" "${item_labels[j]:-"value for ${prev}"}"
            STR="${STR/#"${BASH_REMATCH[0]}"/}"
            ((j++))
          done
          exit
        elif [[ "${type}" != 'flag' ]]; then
          # if it is not a flag, then don't suggest anything
          # a value is expected after
          should_complete=false
          break
        fi
      fi

      for cur_arg in "${argv[@]:0:$((total_args - 1))}"; do
        [[ "${cur_arg}" == "${short}" || "${cur_arg}" == "${long}" ]] && continue 2
      done

      __print_flag_line
      continue
    fi

    local lopt_count="${#long_opts[@]}"
    local sopt_count="${#short_opts[@]}"
    local switch_items="${__barg_additional_val[0]}"
    name="${__barg_additional_names[0]}"
    __barg_additional_val=("${__barg_additional_val[@]:1}")
    __barg_additional_names=("${__barg_additional_names[@]:1}")
    while [[ "${switch_items}" =~ ${__obj_regex__} ]]; do
      local short="${BASH_REMATCH[2]}"
      local long="${BASH_REMATCH[3]}"
      local value="${BASH_REMATCH[5]:-${BASH_REMATCH[7]}}"
      local desc="${BASH_REMATCH[12]:-${BASH_REMATCH[14]:-${desc}}}"

      if [[ -n "${short}" ]]; then
        short="-${short:0:-1}"
        long="--${long}"
      else
        ((${#long} > 1)) && long="--${long}" || {
          short="-${long}"
          long=''
        }
      fi

      for cur_arg in "${argv[@]:0:$((total_args - 1))}"; do
        [[ "${cur_arg}" == "${short}" || "${cur_arg}" == "${long}" ]] && {
          long_opts=("${long_opts[@]:0:lopt_count}")
          short_opts=("${short_opts[@]:0:sopt_count}")
          break 2
        }
      done

      __print_flag_line
      switch_items="${switch_items/#"${BASH_REMATCH[0]}"/}"
    done
  done

  ${should_complete} || return

  # in the main function, the help flag was already found or not
  if ! ${help_message_generation} && [[ "${__barg_opts[help_enabled]}" == 'true' ]]; then
    param=""
    short=""
    long=""
    [[ -n "${__barg_opts[help_short]}" ]] && short="-${__barg_opts[help_short]}"
    [[ -n "${__barg_opts[help_long]}" ]] && long="--${__barg_opts[help_long]}"
    type="flag"
    desc="${__barg_opts[help_desc]}"
    is_req=""
    is_vec=""
    __print_flag_line
  fi

  printf '%s' "${long_opts[@]}" "${short_opts[@]}"
  return
}

function barg::schema_plain_len {
  local s="${1}"
  local pre="${s%%$__barg_schema_special}"
  __barg_schema_len=${#pre}
}

function barg::schema_comment_len {
  local s="${1}"
  local nl=$'\n'
  local pre="${s%%$nl*}"
  __barg_schema_len=${#pre}
}

function barg::schema_dq_len {
  local rest="${1:1}"
  local consumed=1
  while true; do
    local pre="${rest%%\"*}"
    if [[ "${pre}" == "${rest}" ]]; then
      __barg_schema_len=0
      return 1
    fi
    local bs="${pre##*[!\\]}"
    consumed=$((consumed + ${#pre} + 1))
    if ((${#bs} % 2 == 0)); then
      __barg_schema_len=$consumed
      return 0
    fi
    rest="${rest:${#pre}+1}"
  done
}

function barg::schema_sq_len {
  local rest="${1:1}"
  local consumed=1
  while true; do
    local pre="${rest%%\'*}"
    if [[ "${pre}" == "${rest}" ]]; then
      __barg_schema_len=0
      return 1
    fi
    consumed=$((consumed + ${#pre} + 1))
    if [[ "${rest:${#pre}+1:1}" == "'" ]]; then
      consumed=$((consumed + 1))
      rest="${rest:${#pre}+2}"
      continue
    fi
    __barg_schema_len=$consumed
    return 0
  done
}

function barg::schema_trim_left {
  local -n __s="${1}"
  __s="${__s#"${__s%%[![:space:]]*}"}"
}

function barg::schema_expect_char {
  local -n __arg="${1}"
  local expected="${2}"
  local ws="${__arg%%[![:space:]]*}"
  local __rest="${__arg#"${ws}"}"
  local ch="${__rest:0:1}"
  if [[ "${ch}" == "${expected}" ]]; then
    __arg="${__rest:1}"
    return 0
  fi
  __arg="${__rest}"
  return 1
}

function barg::schema_read_word {
  local -n __arg="${1}"
  local -n __out="${2}"
  local ws="${__arg%%[![:space:]]*}"
  local __rest="${__arg#"${ws}"}"
  local stop="${__barg_schema_stop}"
  local __word="${__rest%%$stop*}"
  __arg="${__rest:${#__word}}"
  __out="${__word}"
  [[ -n "${__word}" ]]
}

function barg::schema_peek_word {
  local s="${1}"
  local ws="${s%%[![:space:]]*}"
  local __rest="${s#"${ws}"}"
  local stop="${__barg_schema_stop}"
  __barg_schema_word="${__rest%%$stop*}"
}

function barg::schema_read_string {
  local -n __arg="${1}"
  local -n __out="${2}"
  local ws="${__arg%%[![:space:]]*}"
  local __rest="${__arg#"${ws}"}"
  local ch="${__rest:0:1}"
  if [[ "${ch}" == '"' ]]; then
    if ! barg::schema_dq_len "${__rest}"; then
      __arg="${__rest}"
      __out=""
      return 1
    fi
    local token="${__rest:0:${__barg_schema_len}}"
    local inner="${token:1:${#token}-2}"
    inner="${inner//\\\\/$'\x1f'}"
    inner="${inner//\\n/$'\n'}"
    inner="${inner//\\t/$'\t'}"
    inner="${inner//\\r/$'\r'}"
    inner="${inner//\\\"/\"}"
    inner="${inner//$'\x1f'/\\}"
    __arg="${__rest:${#token}}"
    __out="${inner}"
    return 0
  fi
  if [[ "${ch}" == "'" ]]; then
    if ! barg::schema_sq_len "${__rest}"; then
      __arg="${__rest}"
      __out=""
      return 1
    fi
    local token="${__rest:0:${__barg_schema_len}}"
    local inner="${token:1:${#token}-2}"
    inner="${inner//\'\'/\'}"
    __arg="${__rest:${#token}}"
    __out="${inner}"
    return 0
  fi
  __arg="${__rest}"
  __out=""
  return 1
}

function barg::schema_strip_comments {
  local -n __s="${1}"
  local rest="${__s}"
  local -a out=()
  while [[ -n "${rest}" ]]; do
    barg::schema_plain_len "${rest}"
    local n="${__barg_schema_len}"
    if ((n > 0)); then
      out+=("${rest:0:n}")
      rest="${rest:n}"
      [[ -z "${rest}" ]] && break
    fi
    local ch="${rest:0:1}"
    case "${ch}" in
      '"')
        if barg::schema_dq_len "${rest}"; then
          n="${__barg_schema_len}"
          out+=("${rest:0:n}")
          rest="${rest:n}"
        else
          out+=("${ch}")
          rest="${rest:1}"
        fi
        ;;
      "'")
        if barg::schema_sq_len "${rest}"; then
          n="${__barg_schema_len}"
          out+=("${rest:0:n}")
          rest="${rest:n}"
        else
          out+=("${ch}")
          rest="${rest:1}"
        fi
        ;;
      '#')
        barg::schema_comment_len "${rest}"
        n="${__barg_schema_len}"
        rest="${rest:n}"
        ;;
      *)
        out+=("${ch}")
        rest="${rest:1}"
        ;;
    esac
  done
  local IFS=''
  __s="${out[*]}"
}

function barg::schema_find_block_end {
  local s="${1}"
  local start="${2}"
  local consumed=$((start + 1))
  local rest="${s:consumed}"
  local depth=1
  while [[ -n "${rest}" ]]; do
    barg::schema_plain_len "${rest}"
    local n="${__barg_schema_len}"
    if ((n > 0)); then
      consumed=$((consumed + n))
      rest="${rest:n}"
      [[ -z "${rest}" ]] && break
    fi
    local ch="${rest:0:1}"
    case "${ch}" in
      '"')
        if barg::schema_dq_len "${rest}"; then
          n="${__barg_schema_len}"
          consumed=$((consumed + n))
          rest="${rest:n}"
        else
          consumed=$((consumed + 1))
          rest="${rest:1}"
        fi
        ;;
      "'")
        if barg::schema_sq_len "${rest}"; then
          n="${__barg_schema_len}"
          consumed=$((consumed + n))
          rest="${rest:n}"
        else
          consumed=$((consumed + 1))
          rest="${rest:1}"
        fi
        ;;
      '#')
        barg::schema_comment_len "${rest}"
        n="${__barg_schema_len}"
        consumed=$((consumed + n))
        rest="${rest:n}"
        ;;
      '{')
        depth=$((depth + 1))
        consumed=$((consumed + 1))
        rest="${rest:1}"
        ;;
      '}')
        depth=$((depth - 1))
        if ((depth == 0)); then
          __barg_schema_end="${consumed}"
          return 0
        fi
        consumed=$((consumed + 1))
        rest="${rest:1}"
        ;;
      *)
        consumed=$((consumed + 1))
        rest="${rest:1}"
        ;;
    esac
  done
  __barg_schema_end=-1
  return 1
}

function barg::schema_extract_block {
  local -n __arg="${1}"
  local -n __out="${2}"
  barg::schema_trim_left __arg
  [[ "${__arg:0:1}" == '{' ]] || return 1
  barg::schema_find_block_end "${__arg}" 0 || return 1
  local end="${__barg_schema_end}"
  __out="${__arg:1:end-1}"
  __arg="${__arg:end+1}"
  return 0
}

function barg::schema_quote {
  local s="${1}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  __barg_schema_quoted="\"${s}\""
}

function barg::schema_parse_meta {
  local obj="${1}"
  local is_root="${2}"
  local cmd_name="${3:-}"
  local apply="${4:-true}"
  local key val raw
  while [[ "${obj}" =~ ^${__obi_regex__} ]]; do
    key="${BASH_REMATCH[1]}"
    raw="${BASH_REMATCH[2]}"
    if [[ "${raw:0:1}" == '"' ]]; then
      val="${BASH_REMATCH[3]}"
      val="${val//\\\\/$'\x1f'}"
      val="${val//\\n/$'\n'}"
      val="${val//\\t/$'\t'}"
      val="${val//\\r/$'\r'}"
      val="${val//\\\"/\"}"
      val="${val//$'\x1f'/\\}"
    elif [[ "${raw:0:1}" == "'" ]]; then
      val="${BASH_REMATCH[5]}"
      val="${val//\'\'/\'}"
    else
      val="${BASH_REMATCH[7]}"
    fi
    obj="${obj:${#BASH_REMATCH[0]}}"
    case "${key}" in
      name)
        if ${apply} && [[ -n "${is_root}" ]]; then
          __barg_opts[argv_zero]="${val}"
        fi
        ;;
      summary | desc)
        if [[ -n "${is_root}" ]]; then
          ${apply} && __barg_opts[summary]="${val}"
        elif [[ -n "${cmd_name}" ]]; then
          __barg_schema_meta_summary="${val}"
        fi
        ;;
      version | author)
        ;;
      show_defaults)
        if ${apply}; then
          if [[ -n "${is_root}" ]]; then
            __barg_opts[show_defaults]="${val}"
          elif [[ "${val}" == 'true' ]]; then
            __barg_opts[show_defaults]="true"
          fi
        fi
        ;;
      subcommand_required)
        if ${apply} && [[ -n "${is_root}" ]]; then
          __barg_opts[subcommand_required]="${val}"
        fi
        ;;
      epilog | examples)
        if ${apply} && [[ -n "${is_root}" ]]; then
          mapfile -t __barg_epilog_lines <<< "${val}"
          __barg_opts[epilog_lines]="__barg_epilog_lines"
        fi
        ;;
      spare_args_var)
        if [[ -n "${is_root}" ]]; then
          if ${apply}; then
            case "${val}" in
              '+'* | '*'*) __barg_opts[spare_args_var]="${val}" ;;
              *) __barg_opts[spare_args_var]="*${val}" ;;
            esac
          fi
        elif [[ -n "${cmd_name}" ]]; then
          __barg_schema_meta_spare="${val}"
        fi
        ;;
      *)
        barg::exit_msg "Invalid meta key" "Unknown meta key {acc}${key}{r}"
        ;;
    esac
  done
}

function barg::schema_check_ident {
  local var="${1}"
  if [[ ! "${var}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    barg::exit_msg "Invalid variable name" "Variable name {acc}${var}{r} is not valid"
  fi
  barg::is_in_arr "${var}" "${__ilegal_var_names__[@]}" \
    && barg::exit_msg "Ilegal variable name" "{acc}${var}{r} is a reserved variable name."
}

function barg::schema_parse_option {
  local -n __str="${1}"
  local is_req="${2}"
  local pinned="${3}"
  local scope="${4}"
  local flag_spec="${5}"
  local type_word default="" var desc=""
  if ! barg::schema_expect_char __str ':'; then
    barg::exit_msg "Invalid declaration" "Expected ':' after {acc}${flag_spec}{r}"
  fi
  barg::schema_read_word __str type_word || barg::exit_msg "Invalid declaration" "Missing type for {acc}${flag_spec}{r}"
  local param_type="" enum_type="" is_vec=""
  case "${type_word}" in
    str) param_type="str" ;;
    int) param_type="int" ;;
    num) param_type="num" ;;
    float) param_type="float" ;;
    pid) param_type="int" ;;
    flag) param_type="flag" ;;
    strs) param_type="str"; is_vec="s" ;;
    ints) param_type="int"; is_vec="s" ;;
    nums) param_type="num"; is_vec="s" ;;
    floats) param_type="float"; is_vec="s" ;;
    pids) param_type="int"; is_vec="s" ;;
    *)
      local kind="${__barg_type_kind[${type_word}]:-}"
      if [[ -z "${kind}" ]]; then
        barg::exit_msg "Unknown type" "Type {acc}${type_word}{r} is not defined"
      fi
      case "${kind}" in
        enum)
          param_type="set"
          enum_type="${type_word}"
          ;;
        range) param_type="int" ;;
        regex) param_type="str" ;;
      esac
      ;;
  esac
  if [[ -n "${is_req}" && "${param_type}" == 'flag' ]]; then
    barg::exit_msg "Invalid declaration" "A required flag makes no sense"
  fi
  if ${pinned} && [[ -n "${is_req}" ]]; then
    barg::exit_msg "Invalid pin" "pin set is not allowed"
  fi
  if [[ -z "${is_req}" && "${param_type}" != 'flag' ]]; then
    if [[ -n "${is_vec}" ]]; then
      barg::schema_read_string __str default || default=""
    elif ! barg::schema_read_string __str default; then
      barg::exit_msg "Invalid declaration" "Expected a quoted default value for {acc}${flag_spec}{r}"
    fi
  fi
  if ! barg::schema_expect_char __str '=' || ! barg::schema_expect_char __str '>'; then
    barg::exit_msg "Invalid declaration" "Expected '=>' before output variable for {acc}${flag_spec}{r}"
  fi
  barg::schema_read_word __str var || barg::exit_msg "Invalid declaration" "Missing output variable for {acc}${flag_spec}{r}"
  barg::schema_check_ident "${var}"
  if ! barg::schema_read_string __str desc; then
    desc=""
  fi
  local effective_scope="${scope}"
  if ${pinned} && [[ "${scope}" == '@' ]]; then
    effective_scope=""
  fi
  __signatures+=("${flag_spec}")
  __types+=("${param_type}")
  __variables+=("${var}")
  __defaults+=("${default}")
  __flags+=("${is_req}${is_vec}")
  __descriptions+=("${desc}")
  __barg_scopes+=("${effective_scope}")
  if [[ -n "${enum_type}" ]]; then
    __barg_additional_val+=("${__barg_type_values[${enum_type}]}")
    __barg_additional_names+=("")
    local descs_str="${__barg_type_descs[${enum_type}]:-}"
    if [[ -n "${descs_str}" ]]; then
      local -a labels=()
      local line
      while IFS= read -r line; do labels+=("${line}"); done <<< "${descs_str}"
      declare -ga "BARG_SET_LABELS_${var}"
      local -n labels_ref="BARG_SET_LABELS_${var}"
      labels_ref=("${labels[@]}")
    fi
  fi
  if ${pinned}; then
    __barg_pinned_vars["${var}"]=1
  fi
}

function barg::schema_parse_switch {
  local -n __str="${1}"
  local is_req="${2}"
  local pinned="${3}"
  local scope="${4}"
  local name default="" var value_var="" body object_body="" arg_spec arg_val arg_desc
  if ${pinned} && [[ -n "${is_req}" ]]; then
    barg::exit_msg "Invalid pin" "pin set switch is not allowed"
  fi
  if ! barg::schema_read_string __str name; then
    barg::exit_msg "Invalid switch" "Expected a quoted switch name"
  fi
  if [[ -z "${is_req}" ]]; then
    barg::schema_trim_left __str
    local ch="${__str:0:1}"
    if [[ "${ch}" == '"' || "${ch}" == "'" ]]; then
      barg::schema_read_string __str default || barg::exit_msg "Invalid switch" "Unterminated default string"
    fi
  fi
  if ! barg::schema_expect_char __str '=' || ! barg::schema_expect_char __str '>'; then
    barg::exit_msg "Invalid switch" "Expected '=>' before output variable"
  fi
  barg::schema_read_word __str var || barg::exit_msg "Invalid switch" "Missing output variable"
  barg::schema_check_ident "${var}"
  barg::schema_trim_left __str
  if [[ "${__str:0:1}" != '{' ]]; then
    barg::schema_read_word __str value_var || barg::exit_msg "Invalid switch" "Missing switch block"
  fi
  if ! barg::schema_extract_block __str body; then
    barg::exit_msg "Invalid switch" "Expected '{' to start switch arguments"
  fi
  local args="${body}"
  while true; do
    barg::schema_trim_left args
    [[ -z "${args}" ]] && break
    barg::schema_read_word args arg_spec || break
    if ! barg::schema_expect_char args ':'; then
      barg::exit_msg "Invalid switch" "Expected ':' after {acc}${arg_spec}{r}"
    fi
    barg::schema_trim_left args
    local ch="${args:0:1}"
    if [[ "${ch}" == '"' || "${ch}" == "'" ]]; then
      barg::schema_read_string args arg_val || barg::exit_msg "Invalid switch" "Unterminated value string"
      if ! barg::schema_read_string args arg_desc; then
        barg::exit_msg "Invalid switch" "Expected description string for {acc}${arg_spec}{r}"
      fi
      barg::schema_quote "${arg_val}"
      local qval="${__barg_schema_quoted}"
      barg::schema_quote "${arg_desc}"
      local qdesc="${__barg_schema_quoted}"
      object_body+="${arg_spec}: ${qval} h${qdesc}"$'\n'
    else
      barg::exit_msg "Unsupported switch" "Value-taking switch arguments are not supported yet"
    fi
  done
  local effective_scope="${scope}"
  if ${pinned} && [[ "${scope}" == '@' ]]; then
    effective_scope=""
  fi
  __signatures+=("")
  __types+=("switch")
  __variables+=("${var}")
  __defaults+=("${default}")
  __flags+=("${is_req}")
  __descriptions+=("")
  __barg_scopes+=("${effective_scope}")
  __barg_additional_names+=("${name}")
  __barg_additional_val+=("${object_body}")
  if ${pinned}; then
    __barg_pinned_vars["${var}"]=1
  fi
}

function barg::schema_parse_def {
  local -n __str="${1}"
  local name kind word min max val desc
  barg::schema_read_word __str name || barg::exit_msg "Invalid def" "Missing type name"
  if ! barg::schema_expect_char __str ':'; then
    barg::exit_msg "Invalid def" "Expected ':' after type name {acc}${name}{r}"
  fi
  barg::schema_trim_left __str
  local ch="${__str:0:1}"
  if [[ "${ch}" == '"' || "${ch}" == "'" ]]; then
    local pattern transform
    barg::schema_read_string __str pattern || barg::exit_msg "Invalid def" "Unterminated regex pattern"
    if ! barg::schema_expect_char __str '-' || ! barg::schema_expect_char __str '>'; then
      barg::exit_msg "Invalid def" "Expected '->' in regex type {acc}${name}{r}"
    fi
    barg::schema_read_string __str transform || barg::exit_msg "Invalid def" "Unterminated transform string"
    __barg_type_kind["${name}"]="regex"
    __barg_type_pattern["${name}"]="${pattern}"
    __barg_type_transform["${name}"]="${transform}"
    return
  fi
  barg::schema_read_word __str kind || barg::exit_msg "Invalid def" "Missing type kind for {acc}${name}{r}"
  case "${kind}" in
    enum)
      if ! barg::schema_expect_char __str '['; then
        barg::exit_msg "Invalid def" "Expected '[' after enum"
      fi
      local -a values=() descs=()
      local has_desc=false
      while true; do
        barg::schema_trim_left __str
        [[ "${__str:0:1}" == ']' ]] && {
          __str="${__str:1}"
          break
        }
        if ! barg::schema_read_string __str val; then
          barg::exit_msg "Invalid def" "Expected a quoted enum value"
        fi
        values+=("${val}")
        barg::schema_trim_left __str
        ch="${__str:0:1}"
        if [[ "${ch}" == '"' || "${ch}" == "'" ]]; then
          barg::schema_read_string __str desc || barg::exit_msg "Invalid def" "Unterminated enum description"
          descs+=("${desc}")
          [[ -n "${desc}" ]] && has_desc=true
        else
          descs+=("")
        fi
        barg::schema_trim_left __str
        ch="${__str:0:1}"
        if [[ "${ch}" == ',' ]]; then
          __str="${__str:1}"
        elif [[ "${ch}" == ']' ]]; then
          __str="${__str:1}"
          break
        fi
      done
      local quoted_values=""
      local i
      for ((i = 0; i < ${#values[@]}; i++)); do
        barg::schema_quote "${values[i]}"
        quoted_values+="${__barg_schema_quoted} "
      done
      quoted_values="${quoted_values% }"
      __barg_type_kind["${name}"]="enum"
      __barg_type_values["${name}"]="${quoted_values}"
      if ${has_desc}; then
        local descs_str=""
        for ((i = 0; i < ${#descs[@]}; i++)); do
          descs_str+="${descs[i]}"$'\n'
        done
        descs_str="${descs_str%$'\n'}"
        __barg_type_descs["${name}"]="${descs_str}"
      else
        __barg_type_descs["${name}"]=""
      fi
      ;;
    range)
      barg::schema_read_word __str word || barg::exit_msg "Invalid def" "Missing range bounds"
      if [[ "${word}" == *..* ]]; then
        min="${word%%..*}"
        max="${word#*..}"
        if [[ -z "${max}" ]]; then
          barg::schema_read_word __str max || barg::exit_msg "Invalid def" "Missing range max"
        fi
      else
        min="${word}"
        if ! barg::schema_expect_char __str '.' || ! barg::schema_expect_char __str '.'; then
          barg::exit_msg "Invalid def" "Expected 'min..max' in range type"
        fi
        barg::schema_read_word __str max || barg::exit_msg "Invalid def" "Missing range max"
      fi
      __barg_type_kind["${name}"]="range"
      __barg_type_min["${name}"]="${min}"
      __barg_type_max["${name}"]="${max}"
      ;;
    *)
      barg::exit_msg "Invalid def" "Unknown type kind {acc}${kind}{r}"
      ;;
  esac
}

function barg::schema_parse_shape {
  local -n __str="${1}"
  if ! barg::schema_expect_char __str ':'; then
    barg::exit_msg "Invalid shape" "Expected ':' after shape"
  fi
  __str="${__str#"${__str%%[![:blank:]]*}"}"
  while [[ "${__str:0:1}" == $'\n' ]]; do
    __str="${__str:1}"
    __str="${__str#"${__str%%[![:blank:]]*}"}"
  done
  if [[ "${__str}" == *$'\n'* ]]; then
    __barg_schema_shape="${__str%%$'\n'*}"
    __str="${__str#*$'\n'}"
  else
    __barg_schema_shape="${__str}"
    __str=""
  fi
}

function barg::schema_parse_help {
  local -n __str="${1}"
  local pinned="${2:-false}"
  barg::schema_trim_left __str
  if [[ -z "${__str}" || "${__str:0:1}" == '}' ]]; then
    __barg_opts[help_enabled]=true
    __barg_opts[help_short]='h'
    __barg_opts[help_long]='help'
    __barg_opts[help_desc]='Show this help message and exit'
    return
  fi
  barg::schema_peek_word "${__str}"
  local word="${__barg_schema_word}"
  if [[ -z "${word}" ]]; then
    __barg_opts[help_enabled]=true
    __barg_opts[help_short]='h'
    __barg_opts[help_long]='help'
    __barg_opts[help_desc]='Show this help message and exit'
    return
  fi
  case "${word}" in
    command | shape | meta | def | let | set | pin | unpin | help)
      __barg_opts[help_enabled]=true
      __barg_opts[help_short]='h'
      __barg_opts[help_long]='help'
      __barg_opts[help_desc]='Show this help message and exit'
      return
      ;;
  esac
  barg::schema_read_word __str word
  if [[ "${word}" == '-' ]]; then
    __barg_opts[help_enabled]=false
    return
  fi
  local desc="Show this help message and exit"
  local ident=""
  local desc_set=false
  while true; do
    barg::schema_trim_left __str
    local ch="${__str:0:1}"
    if [[ -z "${ch}" || "${ch}" == '}' ]]; then
      break
    fi
    if [[ "${ch}" == '"' || "${ch}" == "'" ]]; then
      if ${desc_set}; then
        break
      fi
      barg::schema_read_string __str desc || break
      desc_set=true
      continue
    fi
    barg::schema_peek_word "${__str}"
    local next="${__barg_schema_word}"
    if [[ -z "${next}" ]]; then
      break
    fi
    case "${next}" in
      command | shape | meta | def | let | set | pin | unpin | help)
        break
        ;;
    esac
    if [[ -n "${ident}" ]]; then
      break
    fi
    barg::schema_read_word __str ident
  done
  if [[ -n "${ident}" ]]; then
    barg::schema_check_ident "${ident}"
    local scope=""
    if [[ -z "${__barg_schema_current_cmd}" ]]; then
      if ${pinned}; then scope=""; else scope="@"; fi
    fi
    __signatures+=("${word}")
    __types+=("flag")
    __variables+=("${ident}")
    __defaults+=("")
    __flags+=("")
    __descriptions+=("${desc}")
    __barg_scopes+=("${scope}")
    __barg_opts[help_enabled]=false
  else
    local hshort="" hlong=""
    if [[ "${word}" == */* ]]; then
      hshort="${word%%/*}"
      hlong="${word#*/}"
    elif ((${#word} > 1)); then
      hlong="${word}"
    else
      hshort="${word}"
    fi
    __barg_opts[help_enabled]=true
    __barg_opts[help_short]="${hshort}"
    __barg_opts[help_long]="${hlong}"
    __barg_opts[help_desc]="${desc}"
  fi
}

function barg::schema_remove_var {
  local var="${1}"
  [[ -n "${__barg_pinned_vars[${var}]:-}" ]] || return 0
  local -a new_sig=() new_types=() new_flags=() new_vars=() new_defs=() new_descs=() new_scopes=() new_add_val=() new_add_names=()
  local -a old_add_val=("${__barg_additional_val[@]}")
  local -a old_add_names=("${__barg_additional_names[@]}")
  local i t av an
  for ((i = 0; i < ${#__variables[@]}; i++)); do
    t="${__types[i]}"
    av=""
    an=""
    if [[ "${t}" == 'switch' || "${t}" == 'set' ]]; then
      av="${old_add_val[0]}"
      old_add_val=("${old_add_val[@]:1}")
      an="${old_add_names[0]}"
      old_add_names=("${old_add_names[@]:1}")
    fi
    if [[ "${__variables[i]}" == "${var}" ]]; then
      continue
    fi
    new_sig+=("${__signatures[i]}")
    new_types+=("${t}")
    new_flags+=("${__flags[i]}")
    new_vars+=("${__variables[i]}")
    new_defs+=("${__defaults[i]}")
    new_descs+=("${__descriptions[i]}")
    new_scopes+=("${__barg_scopes[i]:-}")
    if [[ "${t}" == 'switch' || "${t}" == 'set' ]]; then
      new_add_val+=("${av}")
      new_add_names+=("${an}")
    fi
  done
  __signatures=("${new_sig[@]}")
  __types=("${new_types[@]}")
  __flags=("${new_flags[@]}")
  __variables=("${new_vars[@]}")
  __defaults=("${new_defs[@]}")
  __descriptions=("${new_descs[@]}")
  __barg_scopes=("${new_scopes[@]}")
  __barg_additional_val=("${new_add_val[@]}")
  __barg_additional_names=("${new_add_names[@]}")
  unset "__barg_pinned_vars[${var}]"
}

function barg::schema_filter_root_only {
  local -a new_sig=() new_types=() new_flags=() new_vars=() new_defs=() new_descs=() new_scopes=() new_add_val=() new_add_names=()
  local -a old_add_val=("${__barg_additional_val[@]}")
  local -a old_add_names=("${__barg_additional_names[@]}")
  local i t av an
  for ((i = 0; i < ${#__variables[@]}; i++)); do
    t="${__types[i]}"
    av=""
    an=""
    if [[ "${t}" == 'switch' || "${t}" == 'set' ]]; then
      av="${old_add_val[0]}"
      old_add_val=("${old_add_val[@]:1}")
      an="${old_add_names[0]}"
      old_add_names=("${old_add_names[@]:1}")
    fi
    if [[ "${__barg_scopes[i]:-}" == '@' ]]; then
      continue
    fi
    new_sig+=("${__signatures[i]}")
    new_types+=("${t}")
    new_flags+=("${__flags[i]}")
    new_vars+=("${__variables[i]}")
    new_defs+=("${__defaults[i]}")
    new_descs+=("${__descriptions[i]}")
    new_scopes+=("${__barg_scopes[i]:-}")
    if [[ "${t}" == 'switch' || "${t}" == 'set' ]]; then
      new_add_val+=("${av}")
      new_add_names+=("${an}")
    fi
  done
  __signatures=("${new_sig[@]}")
  __types=("${new_types[@]}")
  __flags=("${new_flags[@]}")
  __variables=("${new_vars[@]}")
  __defaults=("${new_defs[@]}")
  __descriptions=("${new_descs[@]}")
  __barg_scopes=("${new_scopes[@]}")
  __barg_additional_val=("${new_add_val[@]}")
  __barg_additional_names=("${new_add_names[@]}")
}

function barg::schema_collect_block {
  local -n __src_lines="${1}"
  local start="${2}"
  local rest="${3}"
  local -n __body="${4}"
  local -n __next="${5}"
  local -n __out_lines="${6}"
  __out_lines=()
  __barg_schema_block_single=false
  local prefix="${rest%%\{*}"
  if [[ "${prefix}" == "${rest}" ]]; then
    __body=""
    __next=$((start + 1))
    return 1
  fi
  local open_idx=${#prefix}
  local after="${rest:open_idx+1}"
  local suffix="${after##*\}}"
  if [[ "${suffix}" != "${after}" ]]; then
    local close_idx=$((${#after} - ${#suffix} - 1))
    local content="${after:0:close_idx}"
    __out_lines=("${content}")
    __body="${content}"
    __next=$((start + 1))
    __barg_schema_block_single=true
    return 0
  fi
  local depth=1
  if [[ -n "${after//[[:space:]]/}" ]]; then
    __out_lines+=("${after}")
  fi
  local i=$((start + 1))
  local count=${#__src_lines[@]}
  local line closed=false
  while ((i < count)); do
    line="${__src_lines[i]}"
    local t="${line#"${line%%[![:space:]]*}"}"
    t="${t%"${t##*[![:space:]]}"}"
    if [[ "${t}" == *'{'* && "${t}" == *'}'* ]]; then
      __out_lines+=("${line}")
      i=$((i + 1))
      continue
    fi
    if [[ "${t}" == *'}' ]]; then
      depth=$((depth - 1))
      if ((depth == 0)); then
        if [[ "${t}" != '}' ]]; then
          local before="${line%\}*}"
          [[ -n "${before//[[:space:]]/}" ]] && __out_lines+=("${before}")
        fi
        closed=true
        i=$((i + 1))
        break
      fi
      __out_lines+=("${line}")
      i=$((i + 1))
      continue
    fi
    if [[ "${t}" == *'{' ]]; then
      depth=$((depth + 1))
    fi
    __out_lines+=("${line}")
    i=$((i + 1))
  done
  local IFS=$'\n'
  __body="${__out_lines[*]}"
  __next=$i
  ${closed} && return 0
  return 1
}

function barg::schema_scan_command_meta_lines {
  local -n __lines="${1}"
  local cmd_name="${2}"
  __barg_schema_meta_summary=""
  __barg_schema_meta_spare=""
  local i=0 count=${#__lines[@]}
  local line rest word body next
  local -a __block_lines=()
  while ((i < count)); do
    line="${__lines[i]}"
    line="${line#"${line%%[![:space:]]*}"}"
    if [[ -z "${line}" ]]; then
      ((i++))
      continue
    fi
    [[ "${line:0:1}" == '}' ]] && break
    rest="${line}"
    barg::schema_read_word rest word || {
      ((i++))
      continue
    }
    case "${word}" in
      meta)
        if barg::schema_collect_block __lines "$i" "${rest}" body next __block_lines; then
          local re_sum_dq='(summary|desc)[[:space:]]*:[[:space:]]*"([^"]*)"'
          local re_sum_sq="(summary|desc)[[:space:]]*:[[:space:]]*'([^']*)'"
          local re_spare_dq='spare_args_var[[:space:]]*:[[:space:]]*"([^"]*)"'
          local re_spare_sq="spare_args_var[[:space:]]*:[[:space:]]*'([^']*)'"
          if [[ "${body}" =~ ${re_sum_dq} ]]; then
            __barg_schema_meta_summary="${BASH_REMATCH[2]}"
          elif [[ "${body}" =~ ${re_sum_sq} ]]; then
            __barg_schema_meta_summary="${BASH_REMATCH[2]}"
          fi
          if [[ "${body}" =~ ${re_spare_dq} ]]; then
            __barg_schema_meta_spare="${BASH_REMATCH[1]}"
          elif [[ "${body}" =~ ${re_spare_sq} ]]; then
            __barg_schema_meta_spare="${BASH_REMATCH[1]}"
          fi
        fi
        return 0
        ;;
      command)
        barg::schema_read_string rest _discard || true
        barg::schema_collect_block __lines "$i" "${rest}" body next __block_lines || true
        i=$next
        ;;
      *)
        ((i++))
        ;;
    esac
  done
}

function barg::schema_parse_lines {
  local -n __lines="${1}"
  local scope="${2}"
  local pinned="${3:-false}"
  local is_root_body="${4:-false}"
  local i=0 count=${#__lines[@]}
  local line rest word next next_idx body cname
  local -a block_lines=()
  while ((i < count)); do
    line="${__lines[i]}"
    line="${line#"${line%%[![:space:]]*}"}"
    if [[ -z "${line}" ]]; then
      ((i++))
      continue
    fi
    [[ "${line:0:1}" == '}' ]] && {
      ((i++))
      continue
    }
    rest="${line}"
    barg::schema_read_word rest word || {
      ((i++))
      continue
    }
    case "${word}" in
      meta)
        if ! barg::schema_collect_block __lines "$i" "${rest}" body next block_lines; then
          barg::exit_msg "Invalid meta" "Expected '{' after meta"
        fi
        barg::schema_parse_meta "${body}" "${__barg_schema_is_root}" "${__barg_schema_current_cmd}" "true"
        i=$next
        ;;
      command)
        barg::schema_read_string rest cname || barg::exit_msg "Invalid command" "Expected quoted command name"
        if ! barg::schema_collect_block __lines "$i" "${rest}" body next block_lines; then
          barg::exit_msg "Invalid command" "Expected '{' after command name"
        fi
        if ${is_root_body}; then
          barg::schema_scan_command_meta_lines block_lines "${cname}"
          __barg_command_bodies["${cname}"]="${body}"
          local desc="${__barg_schema_meta_summary}"
          if [[ -n "${__barg_schema_meta_spare}" ]]; then
            case "${__barg_schema_meta_spare}" in
              '+'*) __barg_subcommands["+${cname}"]="${desc}" ;;
              *) __barg_subcommands["*${cname}"]="${desc}" ;;
            esac
          else
            __barg_subcommands["${cname}"]="${desc}"
          fi
        fi
        i=$next
        ;;
      def)
        barg::schema_parse_def rest
        ((i++))
        ;;
      shape)
        barg::schema_parse_shape rest
        ((i++))
        ;;
      let | set)
        local is_req=""
        [[ "${word}" == 'set' ]] && is_req='!'
        barg::schema_read_word rest next || barg::exit_msg "Invalid declaration" "Expected flag or 'switch' after ${word}"
        if [[ "${next}" == 'switch' ]]; then
          if ! barg::schema_collect_block __lines "$i" "${rest}" body next_idx block_lines; then
            barg::exit_msg "Invalid switch" "Expected '{' to start switch arguments"
          fi
          local decl_str
          if ${__barg_schema_block_single}; then
            decl_str="${rest}"
          else
            decl_str="${rest}"$'\n'"${body}"$'\n}'
          fi
          barg::schema_parse_switch decl_str "${is_req}" "${pinned}" "${scope}"
          i=$next_idx
        else
          barg::schema_parse_option rest "${is_req}" "${pinned}" "${scope}" "${next}"
          ((i++))
        fi
        ;;
      pin)
        barg::schema_read_word rest next || barg::exit_msg "Invalid pin" "Expected let, set, or help after pin"
        case "${next}" in
          let | set)
            local is_req=""
            [[ "${next}" == 'set' ]] && is_req='!'
            barg::schema_read_word rest next2 || barg::exit_msg "Invalid pin" "Expected flag or 'switch'"
            if [[ "${next2}" == 'switch' ]]; then
              if ! barg::schema_collect_block __lines "$i" "${rest}" body next_idx block_lines; then
                barg::exit_msg "Invalid switch" "Expected '{' to start switch arguments"
              fi
              local decl_str
              if ${__barg_schema_block_single}; then
                decl_str="${rest}"
              else
                decl_str="${rest}"$'\n'"${body}"$'\n}'
              fi
              barg::schema_parse_switch decl_str "${is_req}" "true" "${scope}"
              i=$next_idx
            else
              barg::schema_parse_option rest "${is_req}" "true" "${scope}" "${next2}"
              ((i++))
            fi
            ;;
          help)
            barg::schema_parse_help rest "true"
            ((i++))
            ;;
          *)
            barg::exit_msg "Invalid pin" "Expected let, set, or help after pin, found {acc}${next}{r}"
            ;;
        esac
        ;;
      unpin)
        if [[ -z "${__barg_schema_current_cmd}" ]]; then
          barg::exit_msg "Invalid unpin" "unpin is only valid inside a command"
        fi
        while barg::schema_read_word rest next; do
          barg::schema_remove_var "${next}"
        done
        ((i++))
        ;;
      help)
        barg::schema_parse_help rest "false"
        ((i++))
        ;;
      *)
        barg::exit_msg "Invalid directive" "Unknown keyword {acc}${word}{r}"
        ;;
    esac
  done
}

# Parse command line arguments based on a
# special definition syntax
# Usage:
#   barg::parse "<command_line>" <<< "${definitions}"
# Example:
# This will have 2 subcommands, and will require
# spare arguments for `echo`
# will have flags (true/false)
# For `tell` will have required (note the `!`) parameters
# ```bash
#   barg::parse "${@}" <<EOF
#     #[always]
#     meta {
#       argv_zero: 'Example'
#       subcommand_required: true
#       help_enabled: true
#       spare_args_var: '+THIS_POSITIONAL_ARGS'
#     }
#
#     commands {
#       tell: 'Send message to someone'
#       *echo: 'Print arguments'
#     }
#
#     @tell ! r/receiver :str => TELL_MESSAGE_RECEIVER
#     @tell ! m/message :str => TELL_MESSAGE
#
#     @echo n/no-lf :flag => ECHO_NO_LINEFEED
#     @ v/verbose :flag => MAIN_VERBOSE
#   EOF
# ```
function barg::parse {
  [[ -p /dev/stdin ]] || return 1
  local __line_0=""
  read -rt 0.1 __line_0
  if [[ "${__line_0}" == '#[always]' ]]; then
    __line_0=''
  else
    ((${#} == 0)) && return 1
  fi

  local __str_regex__='("((\\"|[^"])*)"|'\''((\\'\''|[^'\''])*)'\'')'
  local __val_regex__='("((\\"|[^"])*)"|'\''((\\'\''|[^'\''])*)'\''|(-?[0-9]+|true|false))'
  local __arg_pattern__='[A-Za-z!?@#_.<>]?/?[A-Za-z0-9!?@#_.<>-]+'

  # Int or float
  local __num_regex__='^((-?[0-9]{1,3}(_[0-9]{3})*|-?[0-9]*)|(-?[0-9]{1,3}(_[0-9]{3})+\.([0-9]{3}(_[0-9]{1,3})*|[0-9]{1,3})|-?[0-9]+\.[0-9]+))$'
  local __int_regex__='^(-?[0-9]{1,3}(_[0-9]{3})*|-?[0-9]*)$'
  local __flt_regex__='^(-?[0-9]{1,3}(_[0-9]{3})+\.([0-9]{3}(_[0-9]{1,3})*|[0-9]{1,3})|-?[0-9]+\.[0-9]+)$'
  local __opt_regex__="meta \{(([[:space:]]*([*+]?[A-Za-z_][A-Za-z0-9_-]*)[[:space:]]*:[[:space:]]*${__val_regex__}[[:space:]]*)+)\}"
  local __obi_regex__="[[:space:]]*([*+]?[A-Za-z_][A-Za-z0-9_-]*)[[:space:]]*:[[:space:]]*${__val_regex__}[[:space:]]*"
  local __obj_regex__="[[:space:]]*(([A-Za-z!?@#_.<>]/)?([A-Za-z0-9!?@#_.<>-]+)[[:space:]]*:[[:space:]]*${__val_regex__})[[:space:]]*(h${__str_regex__})?"
  local __lst_regex__="[[:space:]]*${__val_regex__}[[:space:]]*"
  local __def_regex__=(
    '[[:space:]]*(@[a-zA-Z0-9_-]*)?[[:space:]]*(!)?[[:space:]]*('
    "(${__arg_pattern__})[[:space:]]*:(str|float|int|num|flag)(s)?"
    "|(\"((\\\\\"|[^\"])*)\")?[[:space:]]*\{(([[:space:]]*${__arg_pattern__}[[:space:]]*:[[:space:]]*${__val_regex__}[[:space:]]*(h\"((\\\\\"|[^\"])*)\")?[[:space:]]*)+)\}"
    "|(${__arg_pattern__})[[:space:]]*\[(([[:space:]]*${__val_regex__}[[:space:]]*)+)\]"
    ")[[:space:]]*${__val_regex__}?[[:space:]]*"
    '=>[[:space:]]*([a-zA-Z][a-zA-Z0-9_]*)'
    "[[:space:]]*${__val_regex__}?"
  )
  printf -v __def_regex__ '%s' "${__def_regex__[@]}"

  local __ilegal_var_names__=(
    BASH BASH_ENV BASH_SUBSHELL BASHPID BASH_VERSINFO BASH_VERSION CDPATH
    DIRSTACK EDITOR EUID FUNCNAME GLOBIGNORE GROUPS HOME HOSTNAME
    HOSTTYPE IFS IGNOREEOF LC_COLLATE LC_CTYPE LINENO MACHTYPE OLDPWD
    OSTYPE PATH PIPESTATUS PPID PROMPT_COMMAND PS1 PS2 PS3 PS4 PWD
    REPLY SECONDS SHELLOPTS SHLVL TMOUT UID
  )

  local -a STDIN_LINES=()
  local STDIN_STR=''
  local line=''
  mapfile -t STDIN_LINES
  for line in "${__line_0}" "${STDIN_LINES[@]}"; do
    # if line.trim_left().starts_with("#") { continue; }
    [[ "${line#*"${line%%[![:space:]]*}"}" == '#'* ]] && continue
    STDIN_STR+="${line}"$'\n'
  done

  [[ -n "${BARG_COLOR_PALETTE}" ]] && {
    mapfile -t palette <<< "${BARG_COLOR_PALETTE//:/$'\n'}"
    __barg_palette[acc]="\x1b[${palette[0]:-0}m"
    __barg_palette[cmd]="\x1b[${palette[1]:-0}m"
    __barg_palette[req]="\x1b[${palette[2]:-0}m"
    __barg_palette[err]="\x1b[${palette[3]:-0}m"
    __barg_palette[str]="\x1b[${palette[4]:-0}m"
    __barg_palette[any]="\x1b[${palette[5]:-0}m"
  }
  unset palette

  local -a __signatures=()
  local -a __types=()
  local -a __flags=()
  local -a __variables=()
  local -a __defaults=()
  local -a __descriptions=()
  local -a __barg_additional_val=()
  local -a __barg_additional_names=()
  local -a __barg_scopes=()
  local -Ag __barg_type_kind=()
  local -Ag __barg_type_values=()
  local -Ag __barg_type_descs=()
  local -Ag __barg_type_min=()
  local -Ag __barg_type_max=()
  local -Ag __barg_type_pattern=()
  local -Ag __barg_type_transform=()
  local -Ag __barg_command_bodies=()
  local -Ag __barg_pinned_vars=()
  local -a __barg_epilog_lines=()
  local __barg_schema_is_root=""
  local __barg_schema_current_cmd=""
  local __barg_schema_meta_summary=""
  local __barg_schema_meta_spare=""
  local __barg_schema_shape=""
  local __new_schema=false
  local __barg_schema_stop='[]{}[[:space:]:=,>*!"'"'"'#()]'
  local __barg_schema_special="[{}'\"#]*"

  local __trimmed="${STDIN_STR#"${STDIN_STR%%[![:space:]]*}"}"
  if [[ "${__trimmed:0:1}" == '{' ]]; then
    __new_schema=true
  fi

  if ${__new_schema}; then
    local -a schema_lines=()
    local raw
    for raw in "${__line_0}" "${STDIN_LINES[@]}"; do
      [[ -z "${raw//[[:space:]]/}" ]] && continue
      if [[ "${raw}" == *'#'* ]]; then
        barg::schema_strip_comments raw
        [[ -z "${raw//[[:space:]]/}" ]] && continue
      fi
      schema_lines+=("${raw}")
    done
    local root_start=-1
    local i=0
    local trimmed
    for ((i = 0; i < ${#schema_lines[@]}; i++)); do
      trimmed="${schema_lines[i]#"${schema_lines[i]%%[![:space:]]*}"}"
      if [[ "${trimmed:0:1}" == '{' ]]; then
        root_start=$i
        break
      fi
    done
    if ((root_start < 0)); then
      barg::exit_msg "Invalid schema" "Expected a root '{ ... }' block"
    fi
    local root_body="" root_next=0
    local -a root_block_lines=()
    if ! barg::schema_collect_block schema_lines "$root_start" "${trimmed}" root_body root_next root_block_lines; then
      barg::exit_msg "Invalid schema" "Expected a root '{ ... }' block"
    fi
    __barg_schema_is_root="true"
    __barg_schema_current_cmd=""
    barg::schema_parse_lines root_block_lines "@" "false" "true"
  else
    if [[ "${STDIN_STR}" =~ ${__opt_regex__} ]]; then
      local obj="${BASH_REMATCH[1]}"
      # Escapes in string must be escaped
      STDIN_STR="${STDIN_STR/"${BASH_REMATCH[0]//\\/\\\\}"/}"
      while [[ ${obj} =~ ${__obi_regex__} ]]; do
        local key="${BASH_REMATCH[1]}"
        local val="${BASH_REMATCH[3]:-${BASH_REMATCH[5]:-${BASH_REMATCH[7]}}}"
        if [[ " ${!__barg_opts[*]} " != *" ${key} "* ]]; then
          barg::exit_msg "Invalid option" "Option {acc}${key}{r} does not exist"
        fi
        __barg_opts[${key}]="${val}"
        obj="${obj/#"${BASH_REMATCH[0]//\\/\\\\}"/}"
      done
      unset key val obj
    fi
    if [[ "${STDIN_STR}" =~ ${__opt_regex__/#meta/commands} ]]; then
      local obj="${BASH_REMATCH[1]}"
      # Escapes in string must be escaped
      STDIN_STR="${STDIN_STR/"${BASH_REMATCH[0]//\\/\\\\}"/}"
      while [[ ${obj} =~ ${__obi_regex__} ]]; do
        local key="${BASH_REMATCH[1]}"
        local val="${BASH_REMATCH[3]:-${BASH_REMATCH[5]}}"
        __barg_subcommands[${key}]="${val}"
        obj="${obj/#"${BASH_REMATCH[0]//\\/\\\\}"/}"
      done
      unset key val obj
    fi
  fi

  local help_or_completion=false
  local completion_mode=''
  if [[ "${__barg_opts[completion_enabled]}" == 'true' ]]; then
    if [[ "${1}" == '@nucomp' || "${1}" == '@tsvcomp' ]]; then
      help_or_completion=true
      completion_mode="${1}"
      shift 2 # shift @nucomp and progname
    fi
  fi

  declare -g BARG_SUBCOMMAND=""
  local __had_dd=false
  # Try to get the possible sub command
  if [[ "${1}" == '--' ]]; then
    __had_dd=true
  elif [[ -n "${__barg_subcommands[*]}" ]]; then
    local __all_subcommands=("${!__barg_subcommands[@]}")
    if barg::is_in_arr "${1}" "${__all_subcommands[@]#[*+]}"; then
      BARG_SUBCOMMAND="${1}"
      [[ -z "${completion_mode}" ]] && shift 1
    fi
  fi
  local __missing_subcmd=false
  if
    [[ "${__barg_opts[subcommand_required]}" == "true" ]] \
      && [[ -n "${__barg_subcommands[*]}" ]] \
      && [[ -z "${BARG_SUBCOMMAND}" ]]
  then
    __missing_subcmd=true
  fi

  if ${__new_schema} && [[ -n "${BARG_SUBCOMMAND}" ]]; then
    local __cmd_body="${__barg_command_bodies["${BARG_SUBCOMMAND}"]:-}"
    if [[ -n "${__cmd_body}" ]]; then
      local -a cmd_lines=()
      mapfile -t cmd_lines <<< "${__cmd_body}"
      __barg_schema_is_root=""
      __barg_schema_current_cmd="${BARG_SUBCOMMAND}"
      __barg_schema_meta_summary=""
      __barg_schema_meta_spare=""
      barg::schema_parse_lines cmd_lines "" "false" "false"
      if [[ -n "${__barg_schema_meta_spare}" ]]; then
        case "${__barg_schema_meta_spare}" in
          '+'* | '*'*) __barg_opts[spare_args_var]="${__barg_schema_meta_spare}" ;;
          *) __barg_opts[spare_args_var]="*${__barg_schema_meta_spare}" ;;
        esac
      fi
    fi
    barg::schema_filter_root_only
  fi

  local argv=("${@}")
  barg::normalize_args # Normalize joint arguments, from '-abc' to '-a -b -c'

  local help_message_generation=false
  if [[ -z "${completion_mode}" && "${__barg_opts[help_enabled]}" == 'true' ]]; then
    local help_short="${__barg_opts[help_short]}"
    local help_long="${__barg_opts[help_long]}"
    local i=0
    while ((i <= ${#argv[@]})); do
      if [[ "${argv[i]}" == '--' ]]; then
        break
      elif [[ (-n "${help_short}" && "${argv[i]}" == "-${help_short}") || (-n "${help_long}" && "${argv[i]}" == "--${help_long}") ]]; then
        help_or_completion=true
        help_message_generation=true
        break
      fi
      ((i++))
    done
  fi

  local __last_valid_param_def=""
  if ! ${__new_schema}; then
    while [[ "${STDIN_STR}" =~ ${__def_regex__} ]]; do
      STDIN_STR="${STDIN_STR/#"${BASH_REMATCH[0]}"/}"

      if [[ "${BASH_REMATCH[0]}" == "${__last_valid_param_def}" ]]; then
        barg::exit_msg "Invalid directive" "Not able to continue, error before: \n${__last_valid_param_def}"
      fi
      __last_valid_param_def="${BASH_REMATCH[0]}"

      # for i in "${!BASH_REMATCH[@]}"; do printf '%d = %q\n' "${i}" "${BASH_REMATCH[i]}"; done
      local flag_scope="${BASH_REMATCH[1]}" # ?-> Arg subcommand

      # If it's only `@`, the param is for the use without subcommand
      [[ -n "${BARG_SUBCOMMAND}" && "${flag_scope}" == '@' ]] && continue
      [[ -n "${flag_scope:1}" && "${flag_scope:1}" != "${BARG_SUBCOMMAND}" ]] && continue

      local param_is_req="${BASH_REMATCH[2]}"                                               # ?-> Is required
      local param_pattern="${BASH_REMATCH[4]:-${BASH_REMATCH[21]}}"                         # !-> Pattern
      local param_type="${BASH_REMATCH[5]}"                                                 # ?-> Data type
      local param_is_vec="${BASH_REMATCH[6]}"                                               # ?-> is a vec
      local param_switch="${BASH_REMATCH[8]}"                                               # ?-> Switch name
      local param_def_value="${BASH_REMATCH[31]:-${BASH_REMATCH[33]:-${BASH_REMATCH[35]}}}" # ?-> Default value
      local param_var_name="${BASH_REMATCH[36]}"                                            # !-> Variable name
      local param_help_desc="${BASH_REMATCH[38]:-${BASH_REMATCH[40]}}"                      # ?-> Def description

      barg::is_in_arr "${param_var_name}" "${__ilegal_var_names__[@]}" \
        && barg::exit_msg "Ilegal variable name" "{acc}${param_var_name}{r} is a reserved variable name."

      [[ -z "${param_type}" ]] && {
        param_type="${BASH_REMATCH[22]:+set}"
        param_type="${param_type:-switch}"
        __barg_additional_names+=("${param_switch}")
        __barg_additional_val+=("${BASH_REMATCH[10]:-${BASH_REMATCH[22]}}")
      }
      __signatures+=("${param_pattern}")
      __types+=("${param_type}")
      __variables+=("${param_var_name}")
      __defaults+=("${param_def_value}")
      __flags+=("${param_is_req}${param_is_vec}")
      ${help_or_completion} && __descriptions+=("${param_help_desc}")
    done

    # String that is non-zero length after being striped
    # should mean that regex was not able to match...
    # because it's not available and not because the user made some mistakes
    if [[ -n "${STDIN_STR}" ]]; then
      STDIN_STR="${STDIN_STR//$'\n'/}"
      STDIN_STR="${STDIN_STR//\ /}"
      if [[ -n "${STDIN_STR}" ]]; then
        barg::exit_msg "Regex error" "LIBC regex support: GLIBC required"
      fi
    fi
  fi

  local -a __barg_all_additional_val=("${__barg_additional_val[@]}")

  if ! ${help_or_completion} && ${__missing_subcmd}; then
    local __all_subcommands=("${!__barg_subcommands[@]}")
    local -a candidates=()
    local sub
    for sub in "${__all_subcommands[@]}"; do
      candidates+=("${sub#[*+]}")
    done
    barg::usage_line
    if ! ${__had_dd} && [[ -n "${1}" && "${1}" != -* && "${1}" != '--' ]]; then
      local token="${1}"
      local tip=""
      if barg::closest "${token}" "${candidates[@]}"; then
        tip="a similar subcommand exists: '${__barg_closest}'"
      fi
      barg::help_hint
      barg::runtime_error "unrecognized subcommand '${token}'" "" "${tip}" \
        "${__barg_usage_line}" "${__barg_help_hint}"
    fi
    barg::commands_hint
    barg::runtime_error "missing subcommand" "" "" \
      "${__barg_usage_line}" "${__barg_commands_hint}"
  fi

  case "${completion_mode}" in
    '@nucomp')
      barg::dynamic_completion \
        "__signatures" "__types" "__descriptions" "__flags" "__variables" "${argv[@]}" \
        | barg::nucompletion_adapter
      exit
      ;;
    '@tsvcomp')
      barg::dynamic_completion \
        "__signatures" "__types" "__descriptions" "__flags" "__variables" "${argv[@]}"
      exit
      ;;
  esac

  if ${help_message_generation}; then
    barg::gen_help_message \
      "__signatures" "__types" "__descriptions" "__flags"
    exit
  fi

  declare -a BARG_TAKEN_ARGS
  declare -Ag BARG_ARGV_TABLE

  local -Ag __barg_flag_takes_value=()
  local fi=0 fcount="${#__signatures[@]}"
  local -a add_vals=("${__barg_all_additional_val[@]}")
  for ((fi = 0; fi < fcount; fi++)); do
    local sig="${__signatures[fi]}"
    local vtype="${__types[fi]}"
    if [[ "${vtype}" == 'set' ]]; then
      add_vals=("${add_vals[@]:1}")
    fi
    if [[ -n "${sig}" ]]; then
      local takes=0
      [[ "${vtype}" != 'flag' ]] && takes=1
      if [[ "${sig}" == ?'/'* ]]; then
        __barg_flag_takes_value["-${sig%/*}"]="${takes}"
        __barg_flag_takes_value["--${sig#*/}"]="${takes}"
      elif ((${#sig} > 1)); then
        __barg_flag_takes_value["--${sig}"]="${takes}"
      else
        __barg_flag_takes_value["-${sig}"]="${takes}"
      fi
    elif [[ "${vtype}" == 'switch' ]]; then
      local items="${add_vals[0]}"
      add_vals=("${add_vals[@]:1}")
      local STR="${items}"
      while [[ "${STR}" =~ ${__obj_regex__} ]]; do
        local s="${BASH_REMATCH[2]}"
        local l="${BASH_REMATCH[3]}"
        if [[ -n "${s}" ]]; then
          __barg_flag_takes_value["-${s%/*}"]=0
          __barg_flag_takes_value["--${l}"]=0
        elif ((${#l} > 1)); then
          __barg_flag_takes_value["--${l}"]=0
        else
          __barg_flag_takes_value["-${l}"]=0
        fi
        STR="${STR/#"${BASH_REMATCH[0]}"/}"
      done
    fi
  done

  local i=0
  local _last_argv=''
  while ((i < ${#argv[@]})); do
    # skip what is not meant to be flags
    # -- -some other
    # ++ ++++ ^
    [[ "${argv[i]}" == '--' ]] && break
    # skip what does not look like flag
    # maybe --this
    # +++++ ^
    [[ "${argv[i]}" != -* ]] && {
      ((i++))
      continue
    }

    # push flag, and where a possible value is
    _last_argv="${argv[i]}"
    ((i++))

    # always append, since a leading space does not
    # make any changes, but the [ -z "${...}" ] does
    BARG_ARGV_TABLE["${_last_argv}"]+=" ${i}"
    if [[ "${__barg_flag_takes_value[${_last_argv}]:-0}" == '1' ]]; then
      ((i++))
    fi
  done

  # in case of finding a flag at the end, and it expects a value, which is missing
  # if ((${#argv[@]} > 0)) && [[ "${argv[-1]}" == '-'* ]] && [ -n "${_last_argv}" ]; then
  #   local _maybe_flag="${_last_argv#*"${_last_argv%%[!-]*}"}"
  #   ((${#_maybe_flag} == 1)) && _maybe_flag+="/"
  #
  #   for i in "${!__signatures[@]}"; do
  #     echo [[ "${__signatures[i]}" == *"${_maybe_flag}"* ]]
  #     [[ "${__signatures[i]}" == *"${_maybe_flag}"* ]] && {
  #       [[ -n "${__types[i]}" && "${__types[i]}" != 'flag' ]] && {
  #         barg::exit_msg "Missing value" "Expected value for {acc}${_last_argv}{r} is not in command line"
  #       }
  #       break
  #     }
  #   done
  # fi
  # unset i _last_argv _maybe_flag

  local count="${#__variables[@]}"
  for ((i = 0; i < count; i++)); do
    barg::param_set "${__signatures[i]}" "${__variables[i]}" \
      "${__defaults[i]}" "${__types[i]}" "${__flags[i]}"
  done

  local -a valid_flags=()
  local vi=0 vcount="${#__signatures[@]}"
  local -a add_vals=("${__barg_all_additional_val[@]}")
  for ((vi = 0; vi < vcount; vi++)); do
    local sig="${__signatures[vi]}"
    local vtype="${__types[vi]}"
    if [[ "${vtype}" == 'set' ]]; then
      add_vals=("${add_vals[@]:1}")
    fi
    if [[ -n "${sig}" ]]; then
      if [[ "${sig}" == ?'/'* ]]; then
        valid_flags+=("-${sig%/*}" "--${sig#*/}")
      elif ((${#sig} > 1)); then
        valid_flags+=("--${sig}")
      else
        valid_flags+=("-${sig}")
      fi
    elif [[ "${vtype}" == 'switch' ]]; then
      local items="${add_vals[0]}"
      add_vals=("${add_vals[@]:1}")
      local STR="${items}"
      while [[ "${STR}" =~ ${__obj_regex__} ]]; do
        local s="${BASH_REMATCH[2]}"
        local l="${BASH_REMATCH[3]}"
        if [[ -n "${s}" ]]; then
          valid_flags+=("-${s%/*}" "--${l}")
        elif ((${#l} > 1)); then
          valid_flags+=("--${l}")
        else
          valid_flags+=("-${l}")
        fi
        STR="${STR/#"${BASH_REMATCH[0]}"/}"
      done
    fi
  done

  local extras_var_name="${__barg_opts[spare_args_var]}"
  local extras_required=false
  case "${extras_var_name}" in
    '+'*)
      extras_required=true
      extras_var_name="${extras_var_name:1}"
      ;;
    '*'*) extras_var_name="${extras_var_name:1}" ;;
  esac
  if [[ -n "${extras_var_name}" ]]; then
    local extras_count=0
    local i=0
    local after_dd=false
    declare -ga "${extras_var_name}=()"
    local -n extras_ref="${extras_var_name}"
    for ((i = 0; i < ${#argv[@]}; i++)); do
      # options and flags are taken, so skip them
      [[ " ${BARG_TAKEN_ARGS[*]} " == *"${i}"* ]] && continue

      local arg="${argv[i]}"
      if ! ${after_dd} && [[ "${arg}" == '--' ]]; then
        after_dd=true
        continue
      fi
      if ! ${after_dd} && [[ "${arg}" == -* ]]; then
        barg::unknown_flag_error "${arg}"
      fi
      extras_ref+=("${arg}")
      ((extras_count++))
    done
    declare -g "${extras_var_name}_COUNT"="${extras_count}"
  else
    local after_dd=false
    for ((i = 0; i < ${#argv[@]}; i++)); do
      [[ " ${BARG_TAKEN_ARGS[*]} " == *"${i}"* ]] && continue
      local arg="${argv[i]}"
      if ! ${after_dd} && [[ "${arg}" == '--' ]]; then
        after_dd=true
        continue
      fi
      barg::unknown_flag_error "${arg}"
    done
  fi
  unset BARG_TAKEN_ARGS

  if ((extras_count < 1)); then
    if [[ -z "${BARG_SUBCOMMAND}" ]] && ${extras_required}; then
      barg::usage_line
      barg::help_hint
      barg::runtime_error "missing required arguments" "spare arguments are required" "" \
        "${__barg_usage_line}" "${__barg_help_hint}"
    elif [[ -n "${BARG_SUBCOMMAND}" && -n "${__barg_subcommands[+${BARG_SUBCOMMAND}]}" ]]; then
      barg::usage_line
      barg::help_hint
      barg::runtime_error "missing required arguments" \
        "subcommand '${BARG_SUBCOMMAND}' requires spare arguments" "" \
        "${__barg_usage_line}" "${__barg_help_hint}"
    fi
  fi
  return 0
}

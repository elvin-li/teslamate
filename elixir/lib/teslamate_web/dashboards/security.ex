defmodule TeslaMateWeb.Dashboards.Security do
  @moduledoc """
  Read-only SQL lexer, single-pass variable interpolation, and identifier/table
  blocklist for executing TeslaMate's bundled Grafana dashboard SQL queries
  safely inside a read-only PostgreSQL transaction without an external Grafana instance.
  """

  @forbidden_keywords MapSet.new([
    "insert", "update", "delete", "drop", "alter", "truncate", "create",
    "grant", "revoke", "copy", "call", "do", "execute", "prepare", "deallocate",
    "vacuum", "analyze", "cluster", "reindex", "refresh", "lock", "security",
    "reassign", "discard", "listen", "notify", "unlisten", "checkpoint", "load",
    "import", "uescape"
  ])

  @forbidden_identifiers MapSet.new([
    "tokens", "private", "pg_authid", "pg_shadow", "pg_roles", "pg_user",
    "pg_hba_file_rules", "pg_ident_file_mappings", "pg_file_settings",
    "pg_config", "pg_shmem_allocations", "pg_stat_activity", "pg_read_file",
    "pg_read_binary_file", "pg_ls_dir", "pg_stat_file", "pg_current_logfile",
    "pg_sleep", "pg_terminate_backend", "pg_cancel_backend", "pg_reload_conf",
    "pg_rotate_logfile", "pg_export_snapshot", "pg_advisory_lock",
    "pg_advisory_xact_lock", "lo_import", "lo_export", "lo_get", "lo_put",
    "dblink", "dblink_exec", "dblink_connect", "query_to_xmlschema",
    "table_to_xml", "table_to_xmlschema", "database_to_xml", "cursor_to_xml",
    "set_config"
  ])

  @doc """
  Substitutes declared dashboard template variables (`$var`, `${var}`, `${var:pipe}`,
  `${var:csv}`, `${var:raw}`) in a single left-to-right pass so substituted values
  are never re-scanned.
  """
  def interpolate_variables(sql, vars) when is_binary(sql) and is_map(vars) do
    Regex.replace(
      ~r/\$\{([A-Za-z_][A-Za-z0-9_]*)(?::([A-Za-z0-9_]+))?\}|\$([A-Za-z_][A-Za-z0-9_]*)/,
      sql,
      fn full, br_name, fmt, bare_name ->
        cond do
          br_name != "" and not String.starts_with?(br_name, "__") ->
            case Map.fetch(vars, br_name) do
              {:ok, val} -> format_var(val, fmt)
              :error -> full
            end

          bare_name != "" and not String.starts_with?(bare_name, "__") ->
            case Map.fetch(vars, bare_name) do
              {:ok, val} -> sanitize_scalar(val)
              :error -> full
            end

          true ->
            full
        end
      end
    )
  end

  defp format_var(val, "pipe") when is_list(val) do
    val |> Enum.map(&sanitize_scalar/1) |> Enum.join("|")
  end

  defp format_var(val, "csv") when is_list(val) do
    val |> Enum.map(&sanitize_scalar/1) |> Enum.join(",")
  end

  defp format_var(val, _fmt) when is_list(val) do
    val |> Enum.map(&sanitize_scalar/1) |> Enum.join(",")
  end

  defp format_var(val, _fmt), do: sanitize_scalar(val)

  @doc """
  Sanitizes a template variable value to prevent SQL literal breakouts.
  """
  def sanitize_scalar(nil), do: ""
  def sanitize_scalar(val) when is_integer(val) or is_float(val), do: to_string(val)

  def sanitize_scalar(val) when is_binary(val) do
    val
    |> String.replace(~r/[\x00-\x1f\x7f]/, "")
    |> String.replace("'", "")
    |> String.replace("\\", "")
    |> String.replace(";", "")
    |> String.replace("--", "")
    |> String.replace("/*", "")
    |> String.replace("*/", "")
    |> String.slice(0, 120)
  end

  def sanitize_scalar(val), do: val |> to_string() |> sanitize_scalar()

  @doc """
  Lexes `sql` and ensures it is a single read-only `SELECT` / `WITH` query free
  of DDL/DML statements, secret-table access (`private.tokens`), or dangerous
  PostgreSQL administrative functions.
  """
  def validate_read_only_sql(sql) when is_binary(sql) do
    with {:ok, tokens} <- lex_sql(sql),
         :ok <- check_non_empty_lead(tokens),
         :ok <- check_no_multi_statement(tokens),
         :ok <- check_tokens(tokens) do
      :ok
    end
  end

  defp check_non_empty_lead([]), do: {:error, :empty_query}

  defp check_non_empty_lead([{:ident, first} | _]) when first in ["select", "with"], do: :ok
  defp check_non_empty_lead([{:punct, "("} | rest]), do: check_non_empty_lead(rest)
  defp check_non_empty_lead(_), do: {:error, :must_start_with_select_or_with}

  defp check_no_multi_statement(tokens) do
    semis = Enum.with_index(tokens) |> Enum.filter(fn {{type, v}, _} -> type == :punct and v == ";" end)

    case semis do
      [] ->
        :ok

      [{_, idx}] when idx == length(tokens) - 1 ->
        :ok

      _ ->
        {:error, :multiple_statements_forbidden}
    end
  end

  defp check_tokens(tokens) do
    Enum.reduce_while(tokens, :ok, fn
      {:ident, word}, :ok ->
        cond do
          MapSet.member?(@forbidden_keywords, word) ->
            {:halt, {:error, {:forbidden_keyword, word}}}

          MapSet.member?(@forbidden_identifiers, word) ->
            {:halt, {:error, {:forbidden_identifier, word}}}

          true ->
            {:cont, :ok}
        end

      {:unicode_escape, _}, :ok ->
        {:halt, {:error, :unicode_escape_forbidden}}

      _, :ok ->
        {:cont, :ok}
    end)
  end

  defp lex_sql(bin), do: do_lex(bin, [])

  defp do_lex(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp do_lex(<<c, rest::binary>>, acc) when c in [?\s, ?\t, ?\r, ?\n],
    do: do_lex(rest, acc)

  defp do_lex(<<"--", rest::binary>>, acc) do
    case :binary.split(rest, "\n") do
      [_] -> {:ok, Enum.reverse(acc)}
      [_, after_nl] -> do_lex(after_nl, acc)
    end
  end

  defp do_lex(<<"/*", rest::binary>>, acc) do
    case skip_block_comment(rest, 1) do
      {:ok, after_comment} -> do_lex(after_comment, acc)
      :error -> {:error, :unterminated_block_comment}
    end
  end

  defp do_lex(<<u, "&'", _::binary>>, _acc) when u in [?u, ?U],
    do: {:error, :unicode_escape_forbidden}

  defp do_lex(<<u, "&\"", _::binary>>, _acc) when u in [?u, ?U],
    do: {:error, :unicode_escape_forbidden}

  defp do_lex(<<"'", rest::binary>>, acc) do
    case skip_single_quoted(rest) do
      {:ok, after_str} -> do_lex(after_str, [{:str, ""} | acc])
      :error -> {:error, :unterminated_string}
    end
  end

  defp do_lex(<<"\"", rest::binary>>, acc) do
    case skip_double_quoted(rest, []) do
      {:ok, ident, after_id} -> do_lex(after_id, [{:ident, String.downcase(ident)} | acc])
      :error -> {:error, :unterminated_quoted_ident}
    end
  end

  defp do_lex(<<"$", _::binary>> = bin, acc) do
    case Regex.run(~r/^\$([A-Za-z_][A-Za-z0-9_]*)?\$/, bin) do
      [tag | _] ->
        <<_::binary-size(byte_size(tag)), after_open::binary>> = bin

        case :binary.split(after_open, tag) do
          [_] -> {:error, :unterminated_dollar_quote}
          [_, after_close] -> do_lex(after_close, [{:str, ""} | acc])
        end

      nil ->
        <<_, tail::binary>> = bin
        do_lex(tail, acc)
    end
  end

  defp do_lex(<<c, _::binary>> = bin, acc)
       when (c >= ?a and c <= ?z) or (c >= ?A and c <= ?Z) or c == ?_ do
    {word, rest} = take_ident(bin, [])
    do_lex(rest, [{:ident, String.downcase(word)} | acc])
  end

  defp do_lex(<<c, rest::binary>>, acc) when c in [?;, ?(, ?), ?,, ?.] do
    do_lex(rest, [{:punct, <<c>>} | acc])
  end

  defp do_lex(<<_c, rest::binary>>, acc), do: do_lex(rest, acc)

  defp skip_block_comment(<<>>, _depth), do: :error
  defp skip_block_comment(<<"/*", rest::binary>>, depth), do: skip_block_comment(rest, depth + 1)
  defp skip_block_comment(<<"*/", rest::binary>>, 1), do: {:ok, rest}
  defp skip_block_comment(<<"*/", rest::binary>>, depth), do: skip_block_comment(rest, depth - 1)
  defp skip_block_comment(<<_, rest::binary>>, depth), do: skip_block_comment(rest, depth)

  defp skip_single_quoted(<<>>), do: :error
  defp skip_single_quoted(<<"''", rest::binary>>), do: skip_single_quoted(rest)
  defp skip_single_quoted(<<"'", rest::binary>>), do: {:ok, rest}
  defp skip_single_quoted(<<_, rest::binary>>), do: skip_single_quoted(rest)

  defp skip_double_quoted(<<>>, _acc), do: :error
  defp skip_double_quoted(<<"\"\"", rest::binary>>, acc), do: skip_double_quoted(rest, [?" | acc])

  defp skip_double_quoted(<<"\"", rest::binary>>, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp skip_double_quoted(<<c, rest::binary>>, acc), do: skip_double_quoted(rest, [c | acc])

  defp take_ident(<<c, rest::binary>>, acc)
       when (c >= ?a and c <= ?z) or (c >= ?A and c <= ?Z) or (c >= ?0 and c <= ?9) or c == ?_ do
    take_ident(rest, [c | acc])
  end

  defp take_ident(rest, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
end

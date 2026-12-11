defmodule BeamBft.Consensus.WAL do
  @moduledoc """
  Crash-safe write-ahead log.

  Every committed block is appended to the log *before* the validator advances to
  the next height, and each record carries a CRC32 checksum. On recovery the log
  is replayed, entries whose checksums do not match are truncated, and the
  deterministic state machine is rebuilt from the surviving prefix. A WAL is
  therefore crash-recoverable and never silently corrupts state.
  """

  @doc """
  Appends `data` to the WAL at `path` as a record:

      << crc32(4) :: size(32), length(4) :: size(32), data :: binary >>
  """
  @spec append(binary(), binary()) :: :ok
  def append(path, data) do
    crc = :erlang.crc32(data)
    record = <<crc::unsigned-32, byte_size(data)::unsigned-32, data::binary>>
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, record, [:append, :binary])
    :ok
  end

  @doc "Appends many records in a single file write."
  @spec append_many(binary(), [binary()]) :: :ok
  def append_many(_path, []), do: :ok

  def append_many(path, records) do
    blob =
      Enum.map(records, fn data ->
        <<:erlang.crc32(data)::unsigned-32, byte_size(data)::unsigned-32, data::binary>>
      end)

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, blob, [:append, :binary])
    :ok
  end

  @doc """
  Reads and verifies the log. Returns `{:ok, entries}` for an intact log or
  `{:truncated, entries, reason}` where `entries` is the valid prefix (the torn
  tail is discarded as corruption).
  """
  @spec read(binary()) :: {:ok, [binary()]} | {:truncated, [binary()], term()}
  def read(path) do
    case File.read(path) do
      {:ok, bin} -> decode(bin, [])
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> raise "WAL read error at #{path}: #{inspect(reason)}"
    end
  end

  defp decode(<<crc::unsigned-32, len::unsigned-32, data::binary-size(len), rest::binary>>, acc) do
    expected = :erlang.crc32(data)

    if expected == crc do
      decode(rest, [data | acc])
    else
      {:truncated, Enum.reverse(acc), {:crc_mismatch, expected, crc}}
    end
  end

  defp decode(<<>>, acc), do: {:ok, Enum.reverse(acc)}
  defp decode(_torn, acc), do: {:truncated, Enum.reverse(acc), :torn_tail}
end

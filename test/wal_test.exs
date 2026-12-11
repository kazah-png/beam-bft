defmodule BeamBft.Consensus.WALTest do
  @moduledoc """
  Crash-safety of the CRC32 write-ahead log: append/read round-trips, order
  preservation, and correct truncation of a torn/corrupt tail.
  """
  use ExUnit.Case, async: true

  alias BeamBft.Consensus.WAL

  setup do
    dir = Path.join(System.tmp_dir!(), "beam_bft_wal_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    wal = Path.join(dir, "log.wal")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{wal: wal}
  end

  test "append then read returns entries in order with intact checksums", %{wal: wal} do
    assert {:ok, []} = WAL.read(wal)

    WAL.append(wal, :erlang.term_to_binary(%{height: 1, state: "a"}))
    WAL.append(wal, :erlang.term_to_binary(%{height: 2, state: "b"}))
    WAL.append(wal, <<0, 1, 2, 3>>)

    {:ok, entries} = WAL.read(wal)

    assert length(entries) == 3
    assert :erlang.binary_to_term(hd(entries)) == %{height: 1, state: "a"}
    assert :erlang.binary_to_term(Enum.at(entries, 1)) == %{height: 2, state: "b"}
    assert Enum.at(entries, 2) == <<0, 1, 2, 3>>
  end

  test "a torn tail is truncated and the intact prefix is returned", %{wal: wal} do
    WAL.append(wal, :erlang.term_to_binary(:first))
    WAL.append(wal, :erlang.term_to_binary(:second))

    # Corrupt the file by appending garbage bytes (no valid header).
    File.write!(wal, <<1, 2, 3>>, [:append])

    {:truncated, valid, reason} = WAL.read(wal)
    assert valid == Enum.map([:first, :second], &:erlang.term_to_binary/1)
    assert reason == :torn_tail or match?({:crc_mismatch, _, _}, reason)
  end

  test "append_many writes a batch readable in order", %{wal: wal} do
    data = for x <- [:a, :b, :c], do: :erlang.term_to_binary(x)
    WAL.append_many(wal, data)
    {:ok, entries} = WAL.read(wal)
    assert Enum.map(entries, &:erlang.binary_to_term/1) == [:a, :b, :c]
  end
end

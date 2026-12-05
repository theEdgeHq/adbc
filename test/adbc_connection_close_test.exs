defmodule Adbc.ConnectionCloseTest do
  use ExUnit.Case, async: true

  alias Adbc.Connection

  setup do
    database = start_supervised!({Adbc.Database, driver: :duckdb})
    connection = start_supervised!({Connection, database: database}, restart: :temporary)
    observer = self()

    hook = fn
      state, {:in, {:"$gen_call", _, :close}}, _ ->
        send(observer, :closing)
        state

      state, {:in, {:"$gen_call", _, {:command, {:execute, sql, _, _}}}}, _ ->
        send(observer, {:executing, sql})
        state

      state, {:in, {:"$gen_call", _, {:stream, {:query, sql, _, _}}}}, _ ->
        send(observer, {:querying, sql})
        state

      state, _, _ ->
        state
    end

    :ok = :sys.install(connection, {make_ref(), hook, nil})
    %{connection: connection, database: database}
  end

  test "close waits for a borrowed stream and discards queued commands", %{
    connection: connection,
    database: database
  } do
    Connection.execute!(connection, "CREATE TABLE close_probe (id INTEGER)")
    assert_receive {:executing, "CREATE TABLE close_probe (id INTEGER)"}
    observer = self()
    reader = Task.async(fn -> read_stream(connection, observer) end)
    assert_receive :stream_open, 5_000

    sql = "INSERT INTO close_probe VALUES (1)"

    queued = Task.async(fn -> Connection.execute(connection, sql) end)

    assert_receive {:executing, ^sql}

    queued_stream =
      Task.async(fn ->
        Connection.query_pointer(connection, "SELECT 3", fn _ ->
          flunk("the connection ran a queued stream callback during close")
        end)
      end)

    assert_receive {:querying, "SELECT 3"}
    closers = for _ <- 1..2, do: Task.async(fn -> Connection.close(connection) end)

    try do
      for _ <- closers, do: assert_receive(:closing, 5_000)
      assert {:error, %Adbc.Error{state: "08003"}} = Task.await(queued, 2_000)
      assert {:error, %Adbc.Error{state: "08003"}} = Task.await(queued_stream, 2_000)
      assert {:error, %Adbc.Error{state: "08003"}} = Connection.query(connection, "SELECT 2")

      assert {:error, %Adbc.Error{state: "08003"}} =
               Connection.set_option(connection, "adbc.connection.autocommit", "false")

      assert Process.alive?(connection)
    after
      send(reader.pid, :consume)
    end

    assert {:ok, ipc} = Task.await(reader)
    assert byte_size(ipc) > 0
    assert [:ok, :ok] = Task.await_many(closers)
    refute Process.alive?(connection)

    assert {:ok, observer} = Connection.start_link(database: database)

    assert %{"n" => [0]} =
             observer
             |> Connection.query!("SELECT count(*) AS n FROM close_probe")
             |> Adbc.Result.to_map()
  end

  test "close queued during stream release wins over a waiting command", %{connection: connection} do
    observer = self()
    barrier = make_ref()
    reader = Task.async(fn -> read_stream(connection, observer) end)
    assert_receive :stream_open, 5_000

    hold_stream_release(connection, barrier)

    queued =
      Task.async(fn -> Connection.execute(connection, "CREATE TABLE should_not_run (id INT)") end)

    assert_receive {:executing, "CREATE TABLE should_not_run (id INT)"}
    send(reader.pid, :consume)
    assert_receive :releasing, 5_000

    {setting, closer} =
      try do
        key = "adbc.connection.autocommit"
        setting = Task.async(fn -> Connection.set_option(connection, key, "false") end)

        assert_request_waiting(
          connection,
          &match?({:"$gen_call", _, {:option, _, [_, ^key | _]}}, &1)
        )

        closer = Task.async(fn -> Connection.close(connection) end)
        assert_request_waiting(connection, &match?({:"$gen_call", _, :close}, &1))
        {setting, closer}
      after
        send(connection, barrier)
      end

    assert {:ok, _} = Task.await(reader)
    assert {:error, %Adbc.Error{state: "08003"}} = Task.await(queued)
    assert {:error, %Adbc.Error{state: "08003"}} = Task.await(setting)
    assert :ok = Task.await(closer)
  end

  test "close waits for the result of an executing command", %{
    connection: connection,
    database: database
  } do
    Connection.execute!(connection, "CREATE TABLE active_probe (id INTEGER)")
    observer = self()
    barrier = make_ref()
    sql = "INSERT INTO active_probe VALUES (1)"

    hook = fn
      _state, {:in, {:"$gen_call", _, {:command, {:execute, ^sql, _, _}}}}, _ ->
        send(observer, :command_started)

        receive do
          ^barrier -> :done
        after
          5_000 -> :done
        end

      state, _, _ ->
        state
    end

    :ok = :sys.install(connection, {barrier, hook, nil})
    command = Task.async(fn -> Connection.execute(connection, sql) end)
    assert_receive :command_started, 5_000
    closer = Task.async(fn -> Connection.close(connection) end)

    try do
      assert_request_waiting(connection, &match?({:"$gen_call", _, :close}, &1))
      refute Task.yield(closer, 0)
    after
      send(connection, barrier)
    end

    assert {:ok, 1} = Task.await(command)
    assert :ok = Task.await(closer)
    assert {:ok, observer} = Connection.start_link(database: database)

    assert %{"n" => [1]} =
             observer
             |> Connection.query!("SELECT count(*) AS n FROM active_probe")
             |> Adbc.Result.to_map()
  end

  @tag :option_order
  test "connection options preserve the order of commands queued before stream release", %{
    connection: connection
  } do
    Connection.execute!(connection, "CREATE TABLE option_probe (id INT)")
    observer = self()
    barrier = make_ref()
    hold_stream_release(connection, barrier)
    reader = Task.async(fn -> read_stream(connection, observer) end)
    assert_receive :stream_open, 5_000

    sql = "INSERT INTO option_probe VALUES (1)"
    insert = Task.async(fn -> Connection.execute(connection, sql) end)
    assert_receive {:executing, ^sql}

    send(reader.pid, :consume)
    assert_receive :releasing, 5_000
    key = "adbc.connection.autocommit"
    setting = Task.async(fn -> Connection.set_option(connection, key, "false") end)

    try do
      assert_request_waiting(
        connection,
        &match?({:"$gen_call", _, {:option, _, [_, ^key | _]}}, &1)
      )
    after
      send(connection, barrier)
    end

    assert {:ok, _} = Task.await(reader)
    assert {:ok, 1} = Task.await(insert)
    assert :ok = Task.await(setting)
    assert {:ok, _} = Connection.execute(connection, "ROLLBACK")

    assert %{"n" => [1]} =
             connection
             |> Connection.query!("SELECT count(*) AS n FROM option_probe")
             |> Adbc.Result.to_map()
  end

  test "a connection option can complete while the next queued stream is borrowed", %{
    connection: connection
  } do
    observer = self()
    barrier = make_ref()
    hold_stream_release(connection, barrier)
    first = Task.async(fn -> read_stream(connection, observer) end)
    assert_receive :stream_open, 5_000

    second = Task.async(fn -> read_stream(connection, observer, "SELECT 2") end)
    assert_receive {:querying, "SELECT 2"}
    send(first.pid, :consume)
    assert_receive :releasing, 5_000

    key = "adbc.connection.autocommit"
    setting = Task.async(fn -> Connection.set_option(connection, key, "false") end)

    try do
      assert_request_waiting(
        connection,
        &match?({:"$gen_call", _, {:option, _, [_, ^key | _]}}, &1)
      )

      send(connection, barrier)
      assert_receive :stream_open, 5_000
      assert {:ok, :ok} = Task.yield(setting, 2_000)
    after
      send(connection, barrier)
      send(second.pid, :consume)
    end

    assert {:ok, _} = Task.await(first)
    assert {:ok, _} = Task.await(second)
  end

  test "queued commands run in order after returning the stream", %{connection: connection} do
    observer = self()
    reader = Task.async(fn -> read_stream(connection, observer) end)
    assert_receive :stream_open, 5_000

    create = "CREATE TABLE queued_probe (id INT)"
    insert = "INSERT INTO queued_probe VALUES (5)"
    first = Task.async(fn -> Connection.execute(connection, create) end)
    assert_receive {:executing, ^create}
    second = Task.async(fn -> Connection.execute(connection, insert) end)
    assert_receive {:executing, ^insert}

    send(reader.pid, :consume)
    assert {:ok, _} = Task.await(reader)
    assert [{:ok, _}, {:ok, _}] = Task.await_many([first, second])

    assert %{"id" => [5]} =
             connection
             |> Connection.query!("SELECT id FROM queued_probe")
             |> Adbc.Result.to_map()
  end

  test "a borrower can close its connection after returning the stream", %{connection: connection} do
    assert {:ok, :returned} =
             Connection.query_pointer(connection, "SELECT 1", fn _stream ->
               assert_raise ArgumentError, ~r/from its stream callback/, fn ->
                 Connection.close(connection)
               end

               :returned
             end)

    assert :ok = Connection.close(connection)
  end

  test "close finishes after a borrower exits with a stream", %{connection: connection} do
    observer = self()

    {reader, monitor} =
      spawn_monitor(fn ->
        Connection.query_pointer(connection, "SELECT 1", fn _stream ->
          send(observer, :stream_open)

          receive do
            :consume -> :ok
          end
        end)
      end)

    assert_receive :stream_open, 5_000
    closer = Task.async(fn -> Connection.close(connection) end)

    try do
      assert_receive :closing, 5_000
      assert Process.alive?(connection)
    after
      Process.exit(reader, :kill)
    end

    assert_receive {:DOWN, ^monitor, :process, ^reader, :killed}
    assert :ok = Task.await(closer)
    refute Process.alive?(connection)
    assert :ok = Connection.close(connection)
  end

  test "a raising stream callback still lets a waiting close finish", %{connection: connection} do
    observer = self()

    borrower =
      Task.async(fn ->
        assert_raise RuntimeError, "stream callback failed", fn ->
          Connection.query_pointer(connection, "SELECT 1", fn _stream ->
            send(observer, :stream_open)

            receive do
              :raise -> raise "stream callback failed"
            end
          end)
        end
      end)

    assert_receive :stream_open, 5_000
    closer = Task.async(fn -> Connection.close(connection) end)

    try do
      assert_receive :closing, 5_000
      assert Process.alive?(connection)
    after
      send(borrower.pid, :raise)
    end

    assert %RuntimeError{} = Task.await(borrower)
    assert :ok = Task.await(closer)
    refute Process.alive?(connection)
  end

  defp hold_stream_release(connection, barrier) do
    observer = self()

    hook = fn
      _state, {:in, {:"$gen_cast", {:unlock, _}}}, _ ->
        send(observer, :releasing)

        receive do
          ^barrier -> :done
        after
          5_000 -> :done
        end

      state, _, _ ->
        state
    end

    :ok = :sys.install(connection, {barrier, hook, nil})
  end

  defp assert_request_waiting(connection, matches?) do
    assert_request_waiting(connection, matches?, System.monotonic_time(:millisecond) + 2_000)
  end

  defp assert_request_waiting(connection, matches?, deadline) do
    {:messages, messages} = Process.info(connection, :messages)

    cond do
      Enum.any?(messages, matches?) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("the request did not reach the connection")

      true ->
        Process.sleep(5)
        assert_request_waiting(connection, matches?, deadline)
    end
  end

  defp read_stream(connection, observer, sql \\ "SELECT 1") do
    Connection.query_pointer(connection, sql, fn stream ->
      send(observer, :stream_open)

      receive do
        :consume -> Adbc.StreamResult.to_ipc_stream(stream)
      end
    end)
  end
end

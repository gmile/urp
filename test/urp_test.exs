defmodule URPTest do
  use ExUnit.Case, async: false

  import URP.TestFixtures

  @moduletag :integration
  @moduletag timeout: 15_000

  @pdf "writer_pdf_Export"

  # "Text" gives output that can be compared; a PDF differs from run to run.
  defp text(input, opts \\ []), do: URP.convert(input, Keyword.merge([filter: "Text"], opts))

  # The page count from the PDF Pages dictionary (/Type /Pages ... /Count N).
  defp pdf_page_count(pdf) do
    [_, count] = Regex.run(~r|/Type\s*/Pages.*?/Count\s+(\d+)|s, pdf)
    String.to_integer(count)
  end

  describe "convert/2" do
    test "takes a document in memory and returns the result" do
      assert {:ok, text} = text({:binary, build_test_docx("In memory")})
      assert text =~ "In memory"
    end

    @tag :tmp_dir
    test "takes a file and writes a file", %{tmp_dir: dir} do
      input = Path.join(dir, "in.docx")
      output = Path.join(dir, "out.txt")
      File.write!(input, build_test_docx("On disk"))

      assert {:ok, ^output} = URP.convert(input, filter: "Text", output: output)
      assert File.read!(output) =~ "On disk"
    end

    @tag :tmp_dir
    test "reads the result back a chunk at a time", %{tmp_dir: dir} do
      port = Application.get_env(:urp, :default, [])[:port] || 2002
      Application.put_env(:urp, :pools, small_chunks: [port: port, chunk_size: 1024])
      on_exit(fn -> Application.delete_env(:urp, :pools) end)

      docx = File.read!("test/fixtures/sample3.docx")
      output = Path.join(dir, "out.txt")
      {:ok, whole} = text({:binary, docx})

      assert {:ok, ^whole} = text({:binary, docx}, pool: :small_chunks)
      assert {:ok, ^output} = text({:binary, docx}, pool: :small_chunks, output: output)
      assert File.read!(output) == whole
    end

    test "converts real documents in full" do
      docx = File.read!("test/fixtures/sample3.docx")
      xlsx = File.read!("test/fixtures/sample1.xlsx")

      assert {:ok, pdf} = URP.convert({:binary, docx}, filter: @pdf)
      assert pdf_page_count(pdf) >= 2

      assert {:ok, pdf} = URP.convert({:binary, xlsx}, filter: "calc_pdf_Export")
      assert pdf_page_count(pdf) >= 9
    end

    test "exports through any filter soffice has" do
      assert {:ok, markdown} = URP.convert({:binary, build_test_docx()}, filter: "Markdown")
      assert markdown =~ "Hello from URP smoke test"
    end

    test "applies settings, and says which one soffice does not have" do
      cache = "org.openoffice.Office.Common/Cache/GraphicManager"
      opts = [filter_data: [UseLosslessCompression: true, FormsType: 1]]

      settings = [
        {cache, "GraphicMemoryLimit", 500_000_000},
        {cache, "GraphicAllowedIdleTime", 20}
      ]

      assert {:ok, _text} = text({:binary, build_test_docx()}, [settings: settings] ++ opts)

      settings = [{cache, "NoSuchSetting", 1}]

      assert {:error, %URP.Error{reason: :uno, message: "NoSuchSetting"}} =
               text({:binary, build_test_docx()}, [settings: settings] ++ opts)
    end
  end

  describe "a job that fails" do
    @tag :tmp_dir
    test "for want of its input says so, and the next one runs", %{tmp_dir: dir} do
      assert {:error, %URP.Error{reason: :io, message: message}} =
               text(Path.join(dir, "missing.docx"))

      assert message =~ "no such file"
      assert {:ok, _text} = text({:binary, build_test_docx()})
    end

    @tag :tmp_dir
    test "in soffice leaves no output file behind", %{tmp_dir: dir} do
      path = Path.join(dir, "out.pdf")

      assert {:error, %URP.Error{reason: :uno, message: message}} =
               URP.convert({:binary, build_test_docx()}, filter: "no-such-filter", output: path)

      assert is_binary(message)
      refute File.exists?(path)
    end

    @tag :tmp_dir
    test "when the output path cannot be opened says so, and the next one runs", %{tmp_dir: dir} do
      assert {:error, %URP.Error{reason: :io, message: message}} =
               text({:binary, build_test_docx()}, output: Path.join([dir, "missing", "out.txt"]))

      assert message =~ "could not open output"
      assert {:ok, _text} = text({:binary, build_test_docx()})
    end

    def handle_start(_event, _measurements, _metadata, test_pid),
      do: send(test_pid, {:call_started, self()})

    test "because its caller was killed does not stop the next" do
      :telemetry.attach("kill-test", [:urp, :call, :start], &__MODULE__.handle_start/4, self())
      on_exit(fn -> :telemetry.detach("kill-test") end)
      docx = build_test_docx()

      for _ <- 1..5 do
        caller = spawn(fn -> text({:binary, docx}) end)
        assert_receive {:call_started, ^caller}, 5_000
        Process.exit(caller, :kill)
      end

      assert {:ok, _text} = text({:binary, docx})
    end
  end

  describe "a job that outlives its timeout" do
    def handle_drain(_event, measurements, metadata, test_pid) do
      send(test_pid, {:drain, measurements, metadata})
    end

    setup do
      :telemetry.attach(
        "drain-test",
        [:urp, :connection, :drain],
        &__MODULE__.handle_drain/4,
        self()
      )

      on_exit(fn -> :telemetry.detach("drain-test") end)
    end

    test "is seen through by the connection, which then takes the next" do
      assert {:ok, _} = URP.version()
      xlsx = File.read!("test/fixtures/sample1.xlsx")

      for _ <- 1..3 do
        assert {:error, %URP.Error{reason: :timeout}} =
                 URP.convert({:binary, xlsx}, filter: "calc_pdf_Export", timeout: 1)

        assert_receive {:drain, %{duration: duration}, %{result: :ok}}, 30_000
        assert duration > 0
      end

      assert {:ok, _text} = text({:binary, build_test_docx()})
    end
  end

  describe "two callers and one connection" do
    test "each gets its own document" do
      tasks =
        for n <- ["One", "Two"], do: Task.async(fn -> text({:binary, build_test_docx(n)}) end)

      assert [{:ok, one}, {:ok, two}] = Task.await_many(tasks, 15_000)
      assert one =~ "One"
      assert two =~ "Two"
    end
  end

  describe "diagnostics" do
    test "report on soffice, and their ! forms return the same" do
      assert {:ok, version} = URP.version()
      assert version =~ ~r/^\d+\.\d+/
      assert URP.version!() == version

      assert {:ok, locale} = URP.locale()
      assert URP.locale!() == locale

      assert "com.sun.star.frame.Desktop" in URP.services!()
      assert "writer_pdf_Export" in URP.filters!()
      assert "writer8" in URP.types!()
    end
  end

  describe "without soffice" do
    @describetag integration: false

    test "a stub gets the input and options, and answers for convert/2" do
      URP.Test.stub(fn input, opts ->
        assert input == {:binary, "bytes"}
        assert opts[:filter] == "calc_pdf_Export"
        {:ok, "stubbed"}
      end)

      assert {:ok, "stubbed"} = URP.convert({:binary, "bytes"}, filter: "calc_pdf_Export")
    end

    test "a task started by the test uses the test's stub" do
      URP.Test.stub(fn _input, _opts -> {:ok, "parent stub"} end)
      task = Task.async(fn -> URP.convert({:binary, "bytes"}, filter: @pdf) end)

      assert {:ok, "parent stub"} = Task.await(task)
    end

    test "a process the test allows uses the test's stub" do
      URP.Test.stub(fn _input, _opts -> {:ok, "allowed"} end)
      test = self()

      pid =
        spawn(fn ->
          receive do: (:go -> send(test, URP.convert({:binary, "b"}, filter: @pdf)))
        end)

      URP.Test.allow(self(), pid)
      send(pid, :go)

      assert_receive {:ok, "allowed"}
    end

    test "options are checked even when a stub would answer" do
      URP.Test.stub(fn _input, _opts -> flunk("invalid calls must not reach the stub") end)

      for {opts, message} <- [
            {[output: :binary], ~r/required :filter option/},
            {[filter: @pdf, io: :stream], ~r/unknown options \[:io\]/},
            {[filter: @pdf, output: {:invalid, :output}], ~r/invalid value for :output option/},
            {[filter: @pdf, output: fn _ -> :ok end], ~r/invalid value for :output option/},
            {[filter: @pdf, pool: "name"], ~r/invalid value for :pool option/}
          ] do
        assert_raise NimbleOptions.ValidationError, message, fn ->
          URP.convert({:binary, "bytes"}, opts)
        end
      end

      assert_raise FunctionClauseError, fn ->
        apply(URP, :convert, [{:binary, 123}, [filter: @pdf]])
      end
    end

    test "convert!/2 returns the result, and raises URP.Error on failure" do
      opts = [filter: @pdf]

      URP.Test.stub(fn _input, _opts -> {:ok, "bytes"} end)
      assert URP.convert!({:binary, "b"}, opts) == "bytes"

      URP.Test.stub(fn _input, _opts ->
        {:error, URP.Error.exception(reason: :uno, message: "soffice refused")}
      end)

      assert_raise URP.Error, "soffice refused", fn -> URP.convert!({:binary, "b"}, opts) end

      URP.Test.stub(fn _input, _opts -> {:error, URP.Error.exception(reason: :closed)} end)
      assert_raise URP.Error, ~r/closed/, fn -> URP.convert!({:binary, "b"}, opts) end
    end

    test "a pool that is not configured is an error" do
      assert_raise ArgumentError, ~r/pool :nowhere is not configured/, fn ->
        URP.version(pool: :nowhere)
      end
    end
  end
end

defmodule URP.DocTest do
  use ExUnit.Case, async: true
  doctest URP
  doctest URP.Test
end

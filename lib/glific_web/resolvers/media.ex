defmodule GlificWeb.Resolvers.Media do
  @moduledoc """
  Resolver to deal with file uploads, which we send directly to GCS
  """
  alias Glific.AudioFormat
  alias Glific.GCS.GcsWorker
  alias Glific.Users.User

  @doc """
  Upload a file given its extension.

  A caller that knows what it is uploading may cap the size with `max_size_kb`. The client
  checks too, so this is the backstop for a request that did not come from our form — the only
  other bound is `Plug.Parsers`, which admits 20MB.

  It may also name a `folder`, which files the object under `<folder>/<org id>/<uuid>.<ext>`
  rather than the default message-attachment path. The organisation id is taken from the
  request, never from the caller, so one org cannot write into another's prefix.

  """
  @spec upload(Absinthe.Resolution.t(), map(), %{context: map()}) ::
          {:ok, any} | {:error, any}
  def upload(
        _,
        %{media: media, extension: extension, organization_id: organization_id} = args,
        %{context: %{current_user: user}}
      ) do
    with :ok <- within_size_limit(media.path, args[:max_size_kb]),
         {:ok, remote} <- remote_path(args[:folder], user, extension, organization_id) do
      GcsWorker.upload_media(media.path, remote, organization_id)
      |> handle_response()
    end
  end

  # Anchored, and with no "." allowed, so a folder can never climb out of its prefix.
  @folder_format ~r{^[a-z0-9][a-z0-9_-]*(/[a-z0-9][a-z0-9_-]*)*$}

  @spec remote_path(String.t() | nil, User.t(), String.t(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp remote_path(nil, user, extension, _organization_id),
    do: {:ok, remote_name(user, extension)}

  defp remote_path(folder, _user, extension, organization_id) do
    if Regex.match?(@folder_format, folder),
      do: {:ok, "#{folder}/#{organization_id}/#{Ecto.UUID.generate()}.#{extension}"},
      else: {:error, "folder may only contain lowercase letters, digits, dashes and slashes."}
  end

  @spec within_size_limit(String.t(), integer() | nil) :: :ok | {:error, String.t()}
  defp within_size_limit(_path, nil), do: :ok

  # Absinthe's :integer is signed, and a negative limit would reject every upload — the
  # comparison below is true for any size. Refuse the argument rather than the file.
  defp within_size_limit(_path, max_size_kb) when max_size_kb <= 0,
    do: {:error, "max_size_kb must be greater than zero."}

  defp within_size_limit(path, max_size_kb) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > max_size_kb * 1024 ->
        {:error, "File is #{div(size, 1024)}KB. The limit is #{max_size_kb}KB."}

      {:ok, _stat} ->
        :ok

      {:error, reason} ->
        {:error, "Could not read the uploaded file: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  Upload a blob encoded in base64, stored in a WhatsApp-supported format when its bytes are a
  recognised audio container, otherwise under the given extension.
  """
  @spec upload_blob(Absinthe.Resolution.t(), map(), %{context: map()}) ::
          {:ok, any} | {:error, any}
  def upload_blob(
        _,
        %{media: media, extension: extension, organization_id: organization_id},
        %{context: %{current_user: user}}
      ) do
    uuid = Ecto.UUID.generate()
    blob = Base.decode64!(media)

    with {:ok, local_file, stored_extension} <- store_blob(blob, extension, uuid) do
      remote = remote_name(user, stored_extension, uuid)

      local_file
      |> GcsWorker.upload_media(remote, organization_id)
      |> handle_response()
    end
  end

  # The client's extension is not trusted: browsers record WebM (Chrome), Ogg (Firefox) or MP4
  # (Safari) whatever type the recorder is asked for, and WhatsApp checks the bytes.
  @spec store_blob(binary(), String.t(), Ecto.UUID.t()) ::
          {:ok, String.t(), String.t()} | {:error, String.t()}
  defp store_blob(blob, extension, uuid) do
    case AudioFormat.container(blob) do
      :ogg -> store_ogg(blob, uuid)
      container when container in [:webm, :mp4] -> convert_to_ogg_opus(blob, uuid)
      :unknown -> write_local(blob, extension, uuid)
    end
  end

  @spec store_ogg(binary(), Ecto.UUID.t()) ::
          {:ok, String.t(), String.t()} | {:error, String.t()}
  defp store_ogg(blob, uuid) do
    if AudioFormat.opus?(blob),
      do: write_local(blob, "ogg", uuid),
      else: convert_to_ogg_opus(blob, uuid)
  end

  @spec write_local(binary(), String.t(), Ecto.UUID.t()) :: {:ok, String.t(), String.t()}
  defp write_local(blob, extension, uuid) do
    local_file = local_name(extension, uuid)
    File.write!(local_file, blob)
    {:ok, local_file, extension}
  end

  # WhatsApp accepts Ogg only with Opus. Opus audio is copied into Ogg rather than re-encoded,
  # so a browser recording loses nothing; any other codec is re-encoded to Opus. Safari's AAC
  # comes in a fragmented MP4, which Meta's media check rejects, so it is re-encoded too. Source
  # metadata is dropped: Safari's MP4 brands and handler name would otherwise fill the Ogg tags.
  @spec convert_to_ogg_opus(binary(), Ecto.UUID.t()) ::
          {:ok, String.t(), String.t()} | {:error, String.t()}
  defp convert_to_ogg_opus(blob, uuid) do
    {:ok, source_file, _extension} = write_local(blob, "recording", uuid)
    ogg_file = local_name("ogg", uuid)

    ffmpeg_args =
      ["-y", "-i", source_file, "-vn", "-map_metadata", "-1"] ++
        audio_args(AudioFormat.opus?(blob)) ++ ["-f", "ogg", ogg_file]

    result = System.cmd("ffmpeg", ffmpeg_args, stderr_to_stdout: true)
    File.rm(source_file)

    case result do
      {_output, 0} ->
        {:ok, ogg_file, "ogg"}

      {output, exit_code} ->
        File.rm(ogg_file)

        Glific.log_error(
          "Recording conversion to Ogg Opus failed with exit code #{exit_code}: #{String.slice(output, -500, 500)}"
        )

        {:error, "Could not convert the recording to a supported audio format"}
    end
  end

  # Re-encoding resamples to 48 kHz: a 24 kHz source would otherwise come out as narrower-band
  # Opus than any recording Meta has accepted.
  @spec audio_args(boolean()) :: [String.t()]
  defp audio_args(true), do: ["-c:a", "copy"]
  defp audio_args(false), do: ["-c:a", "libopus", "-ar", "48000"]

  @spec local_name(String.t(), Ecto.UUID.t()) :: String.t()
  defp local_name(extension, uuid),
    do: "#{System.tmp_dir!()}/#{uuid}.#{extension}"

  @spec remote_name(User.t(), String.t(), Ecto.UUID.t() | nil) :: String.t()
  defp remote_name(user, extension, uuid \\ Ecto.UUID.generate()),
    do: GcsWorker.outbound_media_path(user, extension, uuid)

  @spec handle_response(any()) :: {:ok, String.t()} | {:error, String.t()}
  defp handle_response(response) do
    response
    |> case do
      {:ok, %{url: url} = _} -> {:ok, url}
      error -> {:error, "Something went wrong #{Glific.SafeLog.safe_inspect(error)}"}
    end
  end
end

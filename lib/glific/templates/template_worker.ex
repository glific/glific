defmodule Glific.Templates.TemplateWorker do
  @moduledoc """
  Using this module to bulk apply template to Gupshup
  """

  require Logger
  alias Glific.{Notification, Notifications, Notifications.Notification, SafeLog, Templates}

  use Oban.Worker,
    queue: :default,
    max_attempts: 2,
    priority: 2

  alias Glific.Repo

  @doc """
  Creating new job for each template
  """
  @spec make_job(list(), non_neg_integer()) :: :ok
  def make_job(templates, organization_id) do
    templates
    |> Enum.each(fn {title, template} ->
      __MODULE__.new(%{template: template, title: title, organization_id: organization_id})
      |> Oban.insert()
    end)
  end

  @doc """
  Create HSM sync job
  """
  @spec create_hsm_sync_job(non_neg_integer()) ::
          {:ok, Oban.Job.t()} | {:error, Oban.Job.changeset()} | term()
  def create_hsm_sync_job(organization_id) do
    __MODULE__.new(%{"organization_id" => organization_id, "sync_hsm" => true},
      unique: [
        # 5 mins
        period: 60 * 5,
        keys: [:organization_id],
        states: [:available, :scheduled, :executing, :retryable]
      ]
    )
    |> Oban.insert()
  end

  @impl Oban.Worker
  @doc """
  Standard perform method to use Oban worker
  """
  @spec perform(Oban.Job.t()) :: :ok | {:cancel, String.t()}
  def perform(
        %Oban.Job{
          args: %{
            "title" => title,
            "organization_id" => organization_id,
            "template" => template
          }
        } = _job
      ) do
    Repo.put_process_state(organization_id)
    Logger.info("Applying template for org_id: #{organization_id} title: #{title}")

    template
    |> process_template()
    |> Templates.create_session_template()
    |> case do
      {:ok, _session_template} ->
        :ok

      {:error, reason} ->
        message = "Failed to apply template #{title}: #{apply_error_message(reason)}"
        send_notification(organization_id, message, Notifications.types().critical)
        {:cancel, message}
    end
  end

  def perform(%Oban.Job{args: %{"organization_id" => org_id, "sync_hsm" => true}}) do
    case Templates.sync_hsms_from_bsp(org_id) do
      :ok ->
        Logger.info("HSM template sync completed successfully for org_id: #{org_id}")

        send_notification(
          org_id,
          "HSM template sync completed successfully.",
          Notifications.types().info
        )

      {:error, reason} ->
        Logger.error(
          "Failed to sync HSM templates for org_id: #{org_id}, reason: #{Glific.SafeLog.safe_inspect(reason)}"
        )

        send_notification(
          org_id,
          "Failed to sync HSM templates: #{Glific.SafeLog.safe_inspect(reason)}",
          Notifications.types().critical
        )
    end

    :ok
  end

  @spec send_notification(non_neg_integer(), String.t(), String.t()) ::
          {:ok, Notification.t()} | {:error, Ecto.Changeset.t()}
  defp send_notification(org_id, message, severity) do
    Notifications.create_notification(%{
      category: "HSM template",
      message: message,
      severity: severity,
      organization_id: org_id,
      entity: %{Provider: "Gupshup"}
    })
  end

  @spec apply_error_message(any()) :: String.t()
  defp apply_error_message([_field, message]) when is_binary(message), do: message

  defp apply_error_message(%Ecto.Changeset{} = changeset),
    do:
      changeset
      |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
      |> SafeLog.safe_inspect()

  defp apply_error_message(reason), do: SafeLog.safe_inspect(reason)

  defp process_template(template) do
    button_type = Glific.safe_string_to_atom(template["button_type"])
    type = Glific.safe_string_to_atom(template["type"])
    buttons = template["buttons"] || []

    template
    |> Glific.atomize_keys()
    |> Map.put(:button_type, button_type)
    |> Map.put(:type, type)
    |> Map.put(:buttons, buttons)
  end
end

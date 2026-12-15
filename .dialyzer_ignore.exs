[
  {":0:unknown_function Function ExUnit.Callbacks.__merge__/3 does not exist."},
  {":0:unknown_function Function ExUnit.CaseTemplate.__proxy__/2 does not exist."},
  {"lib/glific/application.ex", :unknown_function, 113},
  {"lib/glific/processor/consumer_flow.ex", :exact_eq, 261},
  {":0:unknown_function Function Mix.PhilColumns.seeds_path/1 does not exist."},
  {":0:unknown_function Function PhilColumns.Seeder.run/4 does not exist."},
  {":0:unknown_function Function Appsignal.Ecto.handle_event/4 does not exist."},
  {":0:unknown_function Function Phoenix.LiveReloader.call/2 does not exist."},
  {":0:unknown_function Function Phoenix.LiveReloader.init/1 does not exist."},
  {":0:no_return Function GlificWeb.LayoutView.template_not_found/2 has no local return."},
  {"lib/glific_web/views/layout_view.ex"},
  {"lib/glific/flows/contact_field.ex"},
  {"lib/glific_web/channels/user_socket.ex"},
  {"lib/glific_web/misc/http_signature.ex"},
  {"lib/glific/flags/ecto.ex"},
  {"test/support/channel_case.ex"},
  {"test/support/fixtures/web_channel_fixtures.ex"},
  {"test/support/conn_case.ex"},
  {"test/support/data_case.ex"},
  {"lib/glific/clients/stir.ex"},
  {"lib/glific_web/views"},
  {"lib/glific/accounts.ex"},
  {"lib/glific/accounts/user_token.ex"},
  {"lib/glific_web/templates/layout/_user_menu.html.heex"},
  # Mix is not in the PLT, so a mix task's calls into it cannot be resolved.
  {"lib/mix/tasks/glific.docs.index.ex"},
  # OTP 28's dialyzer treats the empty MapSet built by `MapSet.new/0` (inside
  # `Ecto.Multi.new/0`, Stripe's `Request.new_request/1` and our own code) as
  # violating the opaque `MapSet.t()`, so calls taking those structs warn.
  # Re-check whether these are still needed after the Ecto 3.14 upgrade.
  {"lib/glific/ai_evaluations.ex", :call_without_opaque},
  {"lib/glific/ask_glific.ex", :call_without_opaque},
  {"lib/glific/ask_glific.ex", :contract_with_opaque},
  {"lib/glific/assistants.ex", :call_without_opaque},
  {"lib/glific/contacts.ex", :call_without_opaque},
  {"lib/glific/partners.ex", :call_without_opaque},
  {"lib/glific/partners/billing.ex", :call_without_opaque},
  {"lib/glific/third_party/sheets/sheets.ex", :call_without_opaque},
  {"lib/glific_web/controllers/api/v1/trial_account_controller.ex", :call_without_opaque}
]

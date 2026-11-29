defmodule Glific.AI.Tools.Documentation do
  @moduledoc """
  Glific's own documentation, searched and returned for the model to answer from.

  The other tools read an organisation's data; this one reads how Glific works.
  Most support questions turn on both — not only "what is this contact's
  status" but "what does that status mean".

  It returns sections rather than an answer, leaving the reply to the skill.
  """

  alias Glific.Docs

  @behaviour Glific.AI.Tool

  @doc "The documentation search this module offers."
  @impl Glific.AI.Tool
  @spec specs() :: [Glific.AI.Tool.spec()]
  def specs do
    [
      %{
        name: "search_documentation",
        description: """
        Searches Glific's documentation and returns the sections that answer a
        question: how a feature works, what a setting does, what a limit is,
        what an error means, and the exact syntax for flow variables, webhooks
        and templates.

        Use it whenever a question is about how Glific works rather than about
        this organisation's own data — and use it alongside the data tools when
        a question is both, which support questions usually are. Search with
        the words the person used; the index handles their phrasing.

        Each section carries the title of the page it came from, so an answer
        can say where it got something.
        """,
        parameters: [
          query: [
            type: :string,
            required: true,
            doc: "What to look up, in the words the person asked it"
          ],
          limit: [type: :pos_integer, default: 5, doc: "How many sections to return, at most 10"]
        ]
      }
    ]
  end

  @doc "Searches the documentation and returns the matching sections."
  @impl Glific.AI.Tool
  @spec run(String.t(), map()) :: {:ok, term()} | {:error, String.t()}
  def run("search_documentation", %{query: query} = args) do
    case Docs.find(query, limit: min(args[:limit], 10)) do
      [] -> {:error, no_match(query)}
      sections -> {:ok, Enum.map(sections, &as_result/1)}
    end
  end

  # Capped so one long section cannot crowd out the others.
  @max_body 2_000

  # No URL, here or in the body. A model given one writes a neighbouring one
  # when it has no page to hand — a real host and a path that resolves to
  # nothing — and the reader cannot tell the two apart. Naming the page is
  # something it can only get right or leave out.
  defp as_result(section) do
    %{
      title: Docs.title(section),
      section: section.heading_path,
      body: section.body |> without_source() |> truncate()
    }
  end

  @source_line ~r/^\s*📖 Source:.*$\n?/mu

  @spec without_source(String.t()) :: String.t()
  defp without_source(body), do: body |> String.replace(@source_line, "") |> String.trim()

  defp truncate(body) when byte_size(body) <= @max_body, do: body

  defp truncate(body) do
    body |> binary_part(0, @max_body) |> whole_characters() |> Kernel.<>("\n… (continues)")
  end

  # A cut on a byte can land mid-character.
  defp whole_characters(binary) do
    if String.valid?(binary),
      do: binary,
      else: binary |> binary_part(0, byte_size(binary) - 1) |> whole_characters()
  end

  defp no_match(query),
    do: """
    Nothing in the documentation matches "#{query}". Try the words the person \
    used rather than Glific's internal names. If that finds nothing either, \
    this is not documented: say so and ask for the detail that would let you \
    look it up. Do not answer from memory.\
    """
end

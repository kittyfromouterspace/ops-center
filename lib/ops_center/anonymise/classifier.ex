defmodule OpsCenter.Anonymise.Classifier do
  @moduledoc """
  B-5263: what a column probably holds, from its name and type.

    * `:special`: special-category data (GDPR art. 9: health, religion,
      ethnicity, sexuality, union membership, biometric and genetic data), and
      diet and allergies, which reveal health or religion. Defaults to `null`;
      `keep` is refused.
    * `:personal`: names, contact details, addresses, birth dates, bank and
      tax identifiers, document numbers, IP addresses, notes and comments.
    * `:free_text`: text and JSON columns, which can hold anything.
    * `:other`: everything else (ids, counts, flags, timestamps).

  It errs towards flagging: a false positive costs one `keep` line in the
  rules file, a false negative leaks data.
  """

  @special_stems ~w(health medical medication diagnos allerg diet religio faith ethnic racial
                    sexual orientation union biometric genetic disabilit pregnan)

  @personal_tokens ~w(name firstname lastname surname fullname username nickname
                      email mail phone mobile tel telephone fax
                      address street city postcode postal zip
                      birth birthday birthdate dob
                      iban bic tax fiscal fiscale vat ssn passport
                      ip note notes comment comments remark remarks)

  @personal_stems ~w(email phone birth passport iban fiscal address)

  @personal_phrases ~w(id_card identity_card national_id codice_fiscale)

  @free_text_types ~w(text tinytext mediumtext longtext json jsonb citext xml)

  @type kind :: :special | :personal | :free_text | :other

  @spec classify(%{column: String.t(), data_type: String.t()}) :: kind()
  def classify(%{column: column, data_type: type}) do
    name = String.downcase(column)
    tokens = String.split(name, ~r/[^a-z0-9]+/, trim: true)

    cond do
      Enum.any?(@special_stems, &String.contains?(name, &1)) -> :special
      timestamp?(name) -> :other
      personal?(name, tokens) -> :personal
      String.downcase(type || "") in @free_text_types -> :free_text
      true -> :other
    end
  end

  # created_at, username_changed_at: when, not who.
  defp timestamp?(name), do: String.ends_with?(name, "_at")

  defp personal?(name, tokens) do
    Enum.any?(tokens, &(&1 in @personal_tokens)) or
      Enum.any?(@personal_stems, &String.contains?(name, &1)) or
      Enum.any?(@personal_phrases, &String.contains?(name, &1))
  end
end

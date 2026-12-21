defmodule OpsCenter.VictoriaLogs.SelectPasswordTest do
  @moduledoc """
  B-5113: the VictoriaLogs select password reaches ops center through
  `SelectPassword.deliver/2`: checked against the store, then stored encrypted
  and bound to the control plane. A value the store rejects is never stored.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.VictoriaLogs.SelectPassword

  require Ash.Query

  def accepts(_pw), do: :ok
  def rejects(_pw), do: {:error, :rejected}

  defp stored do
    case Secret.get_by_service_and_key("ops_center", "victorialogs_select_password",
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{encrypted_value: enc}} when is_binary(enc) ->
        {:ok, value} = OpsCenter.Vault.decrypt(enc)
        value

      _ ->
        nil
    end
  end

  defp select_binding do
    ContainerBinding
    |> Ash.Query.filter(project_slug == "ops_center" and env_var_name == "VICTORIALOGS_SELECT_PASSWORD")
    |> Ash.read_one!(authorize?: false)
  end

  test "a password the store accepts is stored encrypted and bound to the control plane" do
    assert {:ok, :stored} =
             SelectPassword.deliver("pw-one-0123456789", verify: &__MODULE__.accepts/1)

    assert stored() == "pw-one-0123456789"

    assert %{
             secret_service: "ops_center",
             secret_key: "victorialogs_select_password",
             via: :env_file
           } =
             select_binding()
  end

  test "a password the store rejects is refused and nothing is written" do
    assert {:error, :rejected_by_store} =
             SelectPassword.deliver("wrong-0123456789", verify: &__MODULE__.rejects/1)

    assert stored() == nil
    assert select_binding() == nil
  end

  test "the same password again changes nothing" do
    {:ok, :stored} = SelectPassword.deliver("pw-one-0123456789", verify: &__MODULE__.accepts/1)

    assert {:ok, :unchanged} =
             SelectPassword.deliver("pw-one-0123456789", verify: &__MODULE__.accepts/1)
  end

  test "a rotated password replaces the stored one" do
    {:ok, :stored} = SelectPassword.deliver("pw-one-0123456789", verify: &__MODULE__.accepts/1)

    assert {:ok, :stored} =
             SelectPassword.deliver("pw-two-0123456789", verify: &__MODULE__.accepts/1)

    assert stored() == "pw-two-0123456789"
  end

  test "a binding that points elsewhere is not taken over" do
    {:ok, _} =
      ContainerBinding.create_binding(
        %{
          project_slug: "ops_center",
          env_var_name: "VICTORIALOGS_SELECT_PASSWORD",
          secret_service: "other",
          secret_key: "elsewhere",
          via: :env_file
        },
        authorize?: false
      )

    assert {:error, {:bound_elsewhere, "other/elsewhere"}} =
             SelectPassword.deliver("pw-one-0123456789", verify: &__MODULE__.accepts/1)
  end

  test "an empty or missing password is refused before the store is asked" do
    boom = fn _ -> flunk("the store must not be asked") end
    assert {:error, :empty} = SelectPassword.deliver("", verify: boom)
    assert {:error, :empty} = SelectPassword.deliver(nil, verify: boom)
  end
end

defmodule OpsCenter.Domain.Validations.ProcessSpec do
  @moduledoc """
  B-46: the rules a background-process declaration must meet. The host agent
  checks the same rules again before anything reaches a guest.
  """

  use Ash.Resource.Validation

  @user_re ~r/\A[a-z_][a-z0-9_-]{0,31}\z/
  @max_argv 64
  @max_arg_bytes 4096

  @impl true
  def validate(changeset, _opts, _context) do
    argv = Ash.Changeset.get_attribute(changeset, :argv)
    user = Ash.Changeset.get_attribute(changeset, :run_user)
    dir = Ash.Changeset.get_attribute(changeset, :working_dir)

    with :ok <- argv(argv),
         :ok <- user(user) do
      dir(dir)
    end
  end

  @doc false
  def argv(argv) when is_list(argv) and argv != [] and length(argv) <= @max_argv do
    if Enum.all?(argv, &valid_arg?/1),
      do: :ok,
      else: {:error, field: :argv, message: "every item must be a non-empty string (at most 4096 bytes, no NUL)"}
  end

  def argv(_),
    do: {:error, field: :argv, message: ~s{a non-empty list of strings, e.g. ["php", "artisan", "horizon"] (at most 64)}}

  defp valid_arg?(a), do: is_binary(a) and a != "" and byte_size(a) <= @max_arg_bytes and not String.contains?(a, <<0>>)

  @doc false
  def user(nil), do: :ok

  def user("root"), do: {:error, field: :run_user, message: "root is refused; leave empty to run as the app's user"}

  def user(u) when is_binary(u) do
    if u =~ @user_re,
      do: :ok,
      else: {:error, field: :run_user, message: "a plain user name, e.g. app"}
  end

  def user(_), do: {:error, field: :run_user, message: "a plain user name, e.g. app"}

  @doc false
  def dir(d) when is_binary(d) do
    if String.starts_with?(d, "/") and byte_size(d) <= 256 and not String.contains?(d, "..") and
         d =~ ~r{\A[A-Za-z0-9_./-]+\z},
       do: :ok,
       else: {:error, field: :working_dir, message: "an absolute path without '..' or special characters"}
  end

  def dir(nil), do: :ok
  def dir(_), do: {:error, field: :working_dir, message: "an absolute path"}
end

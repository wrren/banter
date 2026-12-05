defmodule Banter.Repo.Migrations.AddReasoningToMessages do
  use Ecto.Migration

  def change do
    alter table(:messages) do
      add :reasoning, :text
      add :reasoning_details, :map
    end
  end
end

defmodule RetrievalNode.Memory.Caller do
  @moduledoc """
  Who is calling: the board (required) and the task (optional). Every write
  takes one; identity is never read from tool arguments.
  """
  alias RetrievalNode.Memory.{Limits, Scrub}

  @enforce_keys [:board]
  defstruct [:board, :task]

  @type t :: %__MODULE__{board: String.t(), task: String.t() | nil}

  @spec new(term(), term()) :: {:ok, t()} | {:error, Limits.reason() | :secret_rejected}
  def new(board, task) do
    with {:ok, board} <- Limits.name(%{"board" => board}, "board", :required),
         {:ok, board} <- Scrub.identifier(board),
         {:ok, task} <- Limits.name(%{"task" => task}, "task", :optional),
         {:ok, task} <- Scrub.identifier(task) do
      {:ok, %__MODULE__{board: board, task: task}}
    end
  end
end

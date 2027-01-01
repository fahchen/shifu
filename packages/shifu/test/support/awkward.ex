defmodule Shifu.Awkward do
  @moduledoc "Structs of an application that are hard to show."

  defmodule Raises do
    @moduledoc "Can't be inspected."
    defstruct [:value]

    defimpl Inspect do
      def inspect(_struct, _opts), do: raise("not to be seen")
    end
  end

  defmodule Garbled do
    @moduledoc "Isn't text when it is inspected."
    defstruct [:value]

    defimpl Inspect do
      def inspect(_struct, _opts), do: <<255>>
    end
  end
end

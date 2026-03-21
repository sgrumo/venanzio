%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{
        included: ["lib/", "test/"],
        excluded: [~r"/_build/", ~r"/deps/"]
      },
      checks: %{
        enabled: [
          {Credo.Check.Readability.Specs, []},
          {Credo.Check.Readability.AliasAs, []},
          {Credo.Check.Readability.MaxLineLength, [max_length: 200]},
          {Credo.Check.Design.AliasUsage,
           [if_nested_deeper_than: 1, if_called_more_often_than: 2]},
          {Credo.Check.Refactor.ABCSize, [max_size: 40]}
        ],
        disabled: [
          {Credo.Check.Readability.ModuleDoc, []}
        ]
      }
    }
  ]
}

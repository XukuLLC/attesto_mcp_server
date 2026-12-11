defmodule AttestoMCP.Server.SchemaTest do
  use ExUnit.Case, async: true

  alias AttestoMCP.Server.Schema

  test "validates bounded 2020-12 object and array keywords" do
    schema = %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "type" => "object",
      "required" => ["name", "tags"],
      "properties" => %{
        "name" => %{"type" => "string", "minLength" => 2},
        "tags" => %{"type" => "array", "minItems" => 1, "items" => %{"type" => "string"}}
      },
      "additionalProperties" => false
    }

    assert :ok = Schema.validate(%{"name" => "mcp", "tags" => ["one"]}, schema)
    assert {:error, _} = Schema.validate(%{"name" => "x", "tags" => ["one"]}, schema)

    assert {:error, _} =
             Schema.validate(%{"name" => "mcp", "tags" => [], "extra" => true}, schema)
  end

  test "resolves local refs and rejects remote refs" do
    schema = %{
      "$defs" => %{"id" => %{"type" => "integer", "minimum" => 1}},
      "type" => "object",
      "properties" => %{"id" => %{"$ref" => "#/$defs/id"}}
    }

    assert :ok = Schema.validate(%{"id" => 3}, schema)
    assert {:error, _} = Schema.validate(%{"id" => 0}, schema)

    assert {:error, :remote_ref_disabled} =
             Schema.validate(%{"id" => 1}, %{"$ref" => "https://example.invalid/schema.json"})
  end

  test "referenced pattern and patternProperties validators retain the source byte bound" do
    oversized = String.duplicate("a", 257)

    for target <- [
          %{"pattern" => oversized},
          %{"patternProperties" => %{oversized => true}}
        ],
        location <- ["annotation", "default"] do
      schema = %{location => target, "$ref" => "#/" <> location}
      assert {:error, :invalid_pattern} = Schema.validate_schema(schema)
      assert {:error, :invalid_pattern} = Schema.validate(%{}, schema)
    end

    boundary = String.duplicate("a", 256)
    schema = %{"annotation" => %{"pattern" => boundary}, "$ref" => "#/annotation"}
    assert :ok = Schema.validate(boundary, schema)
    assert {:error, :pattern_mismatch} = Schema.validate("different", schema)
  end

  test "oversized regex-looking annotation and literal values remain ordinary data" do
    oversized = String.duplicate("a", 257)
    literal = %{"pattern" => oversized, "patternProperties" => %{oversized => true}}

    schema = %{
      "annotation" => literal,
      "default" => literal,
      "const" => literal,
      "enum" => [literal]
    }

    assert :ok = Schema.validate_schema(schema)
    assert :ok = Schema.validate(literal, schema)
    assert {:error, _} = Schema.validate(%{}, schema)
  end

  test "supports combinators without fetching references" do
    schema = %{
      "oneOf" => [%{"type" => "string"}, %{"type" => "integer"}],
      "not" => %{"const" => "forbidden"}
    }

    assert :ok = Schema.validate("value", schema)
    assert :ok = Schema.validate(5, schema)
    assert {:error, _} = Schema.validate(true, schema)
    assert {:error, _} = Schema.validate("forbidden", schema)
  end

  test "uses JSON numeric and recursive equality for enum and uniqueItems" do
    assert :ok = Schema.validate(1.0, %{"enum" => [1]})

    assert :ok =
             Schema.validate(%{"items" => [%{"value" => 1}]}, %{
               "enum" => [%{"items" => [%{"value" => 1.0}]}]
             })

    assert {:error, :unique_items} =
             Schema.validate([1, 1.0], %{"type" => "array", "uniqueItems" => true})

    assert {:error, :unique_items} =
             Schema.validate(
               [%{"value" => [1]}, %{"value" => [1.0]}],
               %{"type" => "array", "uniqueItems" => true}
             )

    assert :ok = Schema.validate([], %{"type" => "array", "unevaluatedItems" => false})
  end

  test "rejects malformed URI references and hostnames while accepting valid edges" do
    assert {:error, :format} =
             Schema.validate("[%", %{"type" => "string", "format" => "uri-reference"},
               formats: true
             )

    assert {:error, :format} =
             Schema.validate("http://[", %{"type" => "string", "format" => "uri"}, formats: true)

    assert {:error, :format} =
             Schema.validate("foo%ZZbar", %{"type" => "string", "format" => "uri-reference"},
               formats: true
             )

    for value <- [
          "../relative",
          "urn:isbn:0451450523",
          "http://[::1]/resource",
          "//user@[::1]:443/resource",
          "foo%20bar"
        ] do
      assert :ok =
               Schema.validate(value, %{"type" => "string", "format" => "uri-reference"},
                 formats: true
               )
    end

    assert :ok = Schema.validate("http://[::1]/resource", %{"format" => "uri"}, formats: true)

    assert {:error, :format} =
             Schema.validate("path?[::1]", %{"format" => "uri-reference"}, formats: true)

    assert {:error, :format} =
             Schema.validate("http://[not-ip]/", %{"format" => "uri"}, formats: true)

    assert :ok = Schema.validate("example.com", %{"format" => "hostname"}, formats: true)
    assert :ok = Schema.validate("example.com.", %{"format" => "hostname"}, formats: true)
    assert {:error, :format} = Schema.validate(".bad", %{"format" => "hostname"}, formats: true)

    assert {:error, :format} =
             Schema.validate("bad..host", %{"format" => "hostname"}, formats: true)
  end

  test "requires a duration component" do
    schema = %{"type" => "string", "format" => "duration"}

    for value <- ["P", "PT", "P1DT", "PT0.5S"] do
      assert {:error, :format} = Schema.validate(value, schema, formats: true)
    end

    for value <- ["P0D", "PT0S", "P1Y", "P1DT2H"] do
      assert :ok = Schema.validate(value, schema, formats: true)
    end
  end

  test "local pointer array indexes follow JSON Pointer rules" do
    schema = %{
      "x" => [%{"const" => "first"}, %{"const" => "second"}],
      "prefixItems" => [%{"$ref" => "#/x/0"}, %{"$ref" => "#/x/1"}]
    }

    assert :ok = Schema.validate(["first", "second"], schema)

    assert {:error, :unresolved_ref} =
             Schema.validate(["first", "second"], %{"$ref" => "#/x/01", "x" => schema["x"]})
  end

  test "URN resources resolve absolute references and fragments on supported runtimes" do
    urn = "urn:uuid:deadbeef-1234-ffff-ffff-4321feebdaed"
    schema = %{"$id" => urn, "minimum" => 30, "properties" => %{"foo" => %{"$ref" => urn}}}

    assert :ok = Schema.validate_schema(schema)
    assert :ok = Schema.validate(%{"foo" => 37}, schema)
    assert {:error, :minimum} = Schema.validate(%{"foo" => 12}, schema)

    pointer = %{
      "$id" => urn,
      "$defs" => %{"choices" => %{"anyOf" => [false, true]}},
      "$ref" => "#/$defs/choices/anyOf/1"
    }

    assert :ok = Schema.validate(1, pointer)

    assert {:error, :unresolved_ref} =
             Schema.validate_schema(%{pointer | "$ref" => "#/$defs/choices/anyOf/01"})

    nested_urn = "urn:uuid:deadbeef-1234-ffff-ffff-4321feebdaee"

    anchored = %{
      "$id" => urn,
      "$ref" => nested_urn <> "#value",
      "$defs" => %{
        "nested" => %{
          "$id" => nested_urn,
          "$defs" => %{"value" => %{"$anchor" => "value", "type" => "integer"}}
        }
      }
    }

    assert :ok = Schema.validate(1, anchored)
    assert {:error, {:type, "integer"}} = Schema.validate("one", anchored)

    assert {:error, :unresolved_ref} =
             Schema.validate_schema(%{anchored | "$ref" => nested_urn <> "#missing"})
  end

  test "nested pointers use the enclosing resource and reject leading-zero array indexes" do
    schema = %{
      "$defs" => %{"choice" => %{"anyOf" => [false, true]}},
      "properties" => %{"x" => %{"$ref" => "#/$defs/choice/anyOf/01"}}
    }

    assert {:error, :unresolved_ref} = Schema.validate(%{"x" => 1}, schema)

    # The numeric-looking token is a map key in the resource, even though an
    # annotation with the same name is an array beside the nested reference.
    assert :ok =
             Schema.validate(%{"a" => 1}, %{
               "x" => %{"01" => true},
               "properties" => %{"a" => %{"x" => [false, true], "$ref" => "#/x/01"}}
             })

    for index <- ["1", "01"] do
      embedded = %{
        "$id" => "https://example.invalid/embedded",
        "allOf" => [%{"$ref" => "#/choices/" <> index}],
        "choices" => [false, true]
      }

      root = %{"$defs" => %{"embedded" => embedded}, "$ref" => "#/$defs/embedded"}

      if index == "1",
        do: assert(:ok = Schema.validate(1, root)),
        else: assert({:error, :unresolved_ref} = Schema.validate(1, root))
    end

    for reference <- [
          "nested#/$defs/choice/anyOf/01",
          "https://example.invalid/nested#/$defs/choice/anyOf/01"
        ] do
      assert {:error, :unresolved_ref} =
               Schema.validate(1, %{
                 "$id" => "https://example.invalid/root",
                 "$ref" => reference,
                 "$defs" => %{
                   "nested" => %{
                     "$id" => "nested",
                     "$defs" => %{"choice" => %{"anyOf" => [false, true]}}
                   }
                 }
               })
    end
  end

  test "draft-07 does not activate later keywords or anchor annotations" do
    dialect = %{"$schema" => "http://json-schema.org/draft-07/schema#"}
    assert :ok = Schema.validate([1], Map.put(dialect, "prefixItems", [false]))

    assert :ok =
             Schema.validate(%{"a" => 1}, Map.put(dialect, "dependentRequired", %{"a" => ["b"]}))

    assert :ok =
             Schema.validate(%{"a" => 1}, Map.put(dialect, "dependentSchemas", %{"a" => false}))

    assert :ok =
             Schema.validate([1], Map.merge(dialect, %{"contains" => true, "minContains" => 2}))

    assert {:error, :contains} =
             Schema.validate([], Map.merge(dialect, %{"contains" => true, "minContains" => 0}))

    assert :ok =
             Schema.validate_schema(
               Map.put(dialect, "$defs", %{
                 "one" => %{"$anchor" => "same"},
                 "two" => %{"$anchor" => "same"}
               })
             )

    assert {:error, :unresolved_ref} =
             Schema.validate(
               1,
               Map.merge(dialect, %{
                 "$ref" => "#ignored",
                 "annotation" => %{"$anchor" => "ignored", "type" => "integer"}
               })
             )

    assert :ok =
             Schema.validate(
               1,
               Map.merge(dialect, %{
                 "$ref" => "#value",
                 "definitions" => %{"value" => %{"$id" => "#value", "type" => "integer"}}
               })
             )
  end

  test "bounded defaults retain the caller's format-assertion policy" do
    schema = %{"properties" => %{"date" => %{"format" => "date", "default" => "bad"}}}
    assert {:ok, %{"date" => "bad"}} = Schema.apply_property_defaults(%{}, schema, formats: false)
    assert {:error, :format} = Schema.apply_property_defaults(%{}, schema)
    assert {:error, :format} = Schema.apply_property_defaults(%{}, schema, formats: true)
  end

  test "default annotation data is preserved without introducing schema identifiers" do
    default = %{"$id" => 4, "$anchor" => 4, "$dynamicAnchor" => false, "value" => 1}
    schema = %{"properties" => %{"payload" => %{"default" => default, "const" => default}}}
    assert :ok = Schema.validate_schema(schema)
    assert {:ok, %{"payload" => ^default}} = Schema.apply_property_defaults(%{}, schema)

    # A default can also be explicitly referenced as a schema. Its original
    # location must stay addressable in the private compilation copy.
    assert :ok = Schema.validate(1, %{"default" => %{"type" => "integer"}, "$ref" => "#/default"})

    assert {:error, {:type, "integer"}} =
             Schema.validate("1", %{"default" => %{"type" => "integer"}, "$ref" => "#/default"})

    assert {:error, {:invalid_keyword, "title"}} = Schema.validate_schema(%{"title" => 4})
  end

  test "existing public validation failure reasons remain stable" do
    for {value, schema, reason} <- [
          {2, %{"enum" => [1]}, :not_in_enum},
          {2, %{"maximum" => 1}, :maximum},
          {0, %{"minimum" => 1}, :minimum},
          {1, %{"exclusiveMinimum" => 1}, :exclusive_minimum},
          {1, %{"exclusiveMaximum" => 1}, :exclusive_maximum},
          {3, %{"multipleOf" => 2}, :multiple_of},
          {"a", %{"minLength" => 2}, :min_length},
          {"abc", %{"maxLength" => 2}, :max_length},
          {"1", %{"pattern" => "^[a-z]+$"}, :pattern_mismatch},
          {[], %{"minItems" => 1}, :min_items},
          {[1, 2], %{"maxItems" => 1}, :max_items},
          {%{}, %{"minProperties" => 1}, :min_properties},
          {%{"a" => 1}, %{"maxProperties" => 0}, :max_properties},
          {1, %{"anyOf" => [false, false]}, {:any, :mismatch}},
          {1, %{"oneOf" => [true, true]}, {:one, :mismatch}},
          {1, %{"not" => true}, :not_allowed},
          {[1], %{"contains" => false}, :contains},
          {[1], %{"items" => false}, :schema_false},
          {[1, 2],
           %{
             "$schema" => "http://json-schema.org/draft-07/schema#",
             "items" => [true],
             "additionalItems" => false
           }, :additional_items},
          {%{"extra" => true}, %{"anyOf" => [%{"additionalProperties" => false}]},
           {:any, :mismatch}},
          {%{"b" => 2, "c" => 3}, %{"additionalProperties" => false},
           {:additional_properties, ["b", "c"]}},
          {%{"item" => %{"z" => true, "a" => true}},
           %{"allOf" => [%{"properties" => %{"item" => %{"additionalProperties" => false}}}]},
           {:additional_properties, ["a", "z"]}},
          {%{"item" => %{"present" => true}},
           %{"properties" => %{"item" => %{"required" => ["present", "missing"]}}},
           {:required, ["missing"]}},
          {%{"b" => 2}, %{"unevaluatedProperties" => false}, {:unevaluated_properties, ["b"]}}
        ] do
      assert {:error, ^reason} = Schema.validate(value, schema)
    end
  end

  test "conditional errors report a false subschema at the rejected property" do
    schema = %{"if" => true, "then" => %{"additionalProperties" => false}}

    assert {:error, {:schema_validation, %{details: [%{errors: [conditional]}]}}} =
             Schema.validate(%{"bad/key" => true}, schema)

    assert %{
             kind: :"if/then",
             details: [
               %{
                 instanceLocation: "#/bad~1key",
                 schemaLocation: "#/then/additionalProperties",
                 errors: [
                   %{
                     kind: :boolean_schema,
                     message:
                       "additional properties are not allowed but found property 'bad/key'",
                     ctx: %{property: "bad/key"}
                   }
                 ]
               }
               | _
             ]
           } = conditional
  end

  test "applies dialect rules and evaluated annotations only from successful applicators" do
    assert {:error, {:invalid_keyword, "uniqueItems"}} =
             Schema.validate_schema(%{"uniqueItems" => "yes"})

    tuple_schema = %{"items" => [%{"type" => "string"}]}

    assert {:error, {:invalid_keyword, "items"}} = Schema.validate_schema(tuple_schema)

    assert :ok =
             Schema.validate_schema(%{
               "$schema" => "http://json-schema.org/draft-07/schema#",
               "items" => [%{"type" => "string"}]
             })

    assert {:error, {:invalid_keyword, "exclusiveMinimum"}} =
             Schema.validate_schema(%{"exclusiveMinimum" => true})

    assert {:error, {:invalid_keyword, "exclusiveMaximum"}} =
             Schema.validate_schema(%{"exclusiveMaximum" => false})

    assert :ok = Schema.validate(%{"" => 1}, %{"required" => [""]})

    assert :ok =
             Schema.validate(%{"extra" => "ok"}, %{
               "additionalProperties" => %{"type" => "string"},
               "unevaluatedProperties" => false
             })

    assert {:error, _} =
             Schema.validate(%{"a" => "ok", "b" => "bad"}, %{
               "anyOf" => [
                 %{"properties" => %{"a" => %{"type" => "string"}}},
                 %{"properties" => %{"b" => %{"type" => "integer"}}}
               ],
               "unevaluatedProperties" => false
             })

    assert :ok =
             Schema.validate(%{"kind" => "a", "x" => 1}, %{
               "if" => %{"properties" => %{"kind" => %{"const" => "a"}}},
               "then" => %{"properties" => %{"x" => %{"type" => "integer"}}},
               "unevaluatedProperties" => false
             })

    assert :ok =
             Schema.validate(%{"x" => 1}, %{
               "$defs" => %{"props" => %{"properties" => %{"x" => %{"type" => "integer"}}}},
               "$ref" => "#/$defs/props",
               "unevaluatedProperties" => false
             })

    assert :ok =
             Schema.validate(%{"trigger" => true, "dependent" => 1}, %{
               "properties" => %{"trigger" => %{"type" => "boolean"}},
               "dependentSchemas" => %{
                 "trigger" => %{"properties" => %{"dependent" => %{"type" => "integer"}}}
               },
               "unevaluatedProperties" => false
             })

    assert :ok =
             Schema.validate(["head", 2], %{
               "prefixItems" => [%{"type" => "string"}],
               "items" => %{"type" => "integer"},
               "unevaluatedItems" => false
             })

    assert :ok =
             Schema.validate([1], %{
               "$defs" => %{"tuple" => %{"prefixItems" => [%{"type" => "integer"}]}},
               "$ref" => "#/$defs/tuple",
               "unevaluatedItems" => false
             })

    assert :ok =
             Schema.validate([1], %{
               "$defs" => %{"tuple" => %{"prefixItems" => [%{"type" => "integer"}]}},
               "allOf" => [%{"$ref" => "#/$defs/tuple"}],
               "unevaluatedItems" => false
             })

    assert {:error, :unevaluated_items} =
             Schema.validate([1, 2], %{
               "$defs" => %{"tuple" => %{"prefixItems" => [%{"type" => "integer"}]}},
               "allOf" => [%{"$ref" => "#/$defs/tuple"}],
               "unevaluatedItems" => false
             })

    assert :ok =
             Schema.validate(%{"x" => 1}, %{
               "$defs" => %{"props" => %{"properties" => %{"x" => %{"type" => "integer"}}}},
               "allOf" => [%{"$ref" => "#/$defs/props"}],
               "unevaluatedProperties" => false
             })

    assert {:error, _} =
             Schema.validate(["head", 2], %{
               "prefixItems" => [%{"type" => "string"}],
               "unevaluatedItems" => false
             })

    assert {:error, :unresolved_ref} =
             Schema.validate(1, %{"$ref" => "#/x/1x", "x" => [%{"type" => "integer"}]})

    assert :ok =
             Schema.validate_schema(%{
               "$defs" => %{
                 "first" => %{"$anchor" => "first", "type" => "string"},
                 "second" => %{"$anchor" => "second", "type" => "integer"}
               },
               "$ref" => "#second"
             })

    assert {:error, :duplicate_anchor} =
             Schema.validate_schema(%{
               "$defs" => %{
                 "one" => %{"$anchor" => "same"},
                 "two" => %{"$anchor" => "same"}
               }
             })
  end

  test "rejects exponential $ref fan-out at compile and tool registration within the node cap" do
    doubling_schema = fn levels ->
      defs =
        Map.new(0..(levels - 1), fn index ->
          definition =
            if index == levels - 1 do
              %{"type" => "integer"}
            else
              %{
                "allOf" => [
                  %{"$ref" => "#/$defs/l#{index + 1}"},
                  %{"$ref" => "#/$defs/l#{index + 1}"}
                ]
              }
            end

          {"l#{index}", definition}
        end)

      %{
        "type" => "object",
        "properties" => %{"x" => %{"$ref" => "#/$defs/l0"}},
        "$defs" => defs
      }
    end

    # 8 levels expands to 2^8 - 1 = 255 $ref resolutions (within the 500-expansion cap).
    assert :ok = Schema.validate_schema(doubling_schema.(8))

    # 9 levels (2^9 - 1 = 511) and 22 levels (2^22 - 1) fit in 500 nodes but exceed the cap.
    assert {:error, :schema_too_complex} = Schema.validate_schema(doubling_schema.(9))
    assert {:error, :schema_too_complex} = Schema.validate_schema(doubling_schema.(22))

    # Draft-07 doubling chains are refused by the same expansion bound.
    draft7_doubling =
      %{
        "$schema" => "http://json-schema.org/draft-07/schema#",
        "definitions" =>
          Map.new(0..9, fn index ->
            definition =
              if index == 9 do
                %{"type" => "integer"}
              else
                %{
                  "allOf" => [
                    %{"$ref" => "#/definitions/l#{index + 1}"},
                    %{"$ref" => "#/definitions/l#{index + 1}"}
                  ]
                }
              end

            {"l#{index}", definition}
          end),
        "$ref" => "#/definitions/l0"
      }

    assert {:error, :schema_too_complex} = Schema.validate_schema(draft7_doubling)

    # Exact compile-time count boundary: 20 properties * (1 + 24 chain hops) = 500 expansions.
    chain_defs =
      Map.new(0..24, fn index ->
        definition =
          if index == 24,
            do: %{"type" => "integer"},
            else: %{"$ref" => "#/$defs/d#{index + 1}"}

        {"d#{index}", definition}
      end)

    at_limit_props = Map.new(1..20, fn i -> {"p#{i}", %{"$ref" => "#/$defs/d0"}} end)
    at_limit_schema = %{"type" => "object", "properties" => at_limit_props, "$defs" => chain_defs}
    assert :ok = Schema.validate_schema(at_limit_schema)

    over_limit_schema =
      put_in(at_limit_schema, ["properties", "extra"], %{"$ref" => "#/$defs/d24"})

    assert {:error, :schema_too_complex} = Schema.validate_schema(over_limit_schema)

    # Tool registration rejects the 22-level doubling chain immediately.
    {:ok, server} = start_supervised(AttestoMCP.Server)

    assert {:error, {:invalid_schema, :schema_too_complex}} =
             AttestoMCP.Server.register_tool(server, "fanout_tool", %{
               description: "Exponential ref fan-out",
               input_schema: doubling_schema.(22),
               handler: fn params, _ctx -> {:ok, params} end
             })

    # Legitimate recursive tree schemas and embedded meta-schema refs stay accepted.
    recursive_tree = %{
      "type" => "object",
      "$defs" => %{
        "node" => %{
          "type" => "object",
          "properties" => %{
            "value" => %{"type" => "string"},
            "children" => %{"type" => "array", "items" => %{"$ref" => "#/$defs/node"}}
          }
        }
      },
      "properties" => %{"root" => %{"$ref" => "#/$defs/node"}}
    }

    assert :ok = Schema.validate_schema(recursive_tree)
    assert :ok = Schema.validate(%{"root" => %{"value" => "a", "children" => []}}, recursive_tree)

    assert :ok =
             Schema.validate_schema(%{
               "type" => "object",
               "properties" => %{
                 "meta" => %{"$ref" => "https://json-schema.org/draft/2020-12/schema"}
               }
             })
  end

  test "enforces a per-validation $ref resolution count limit" do
    max_resolutions = Schema.max_ref_resolutions()

    array_ref_schema = %{
      "type" => "array",
      "items" => %{"$ref" => "#/$defs/item"},
      "$defs" => %{"item" => %{"type" => "integer"}}
    }

    assert :ok = Schema.validate(List.duplicate(1, max_resolutions), array_ref_schema)

    assert {:error, :ref_resolution_limit} =
             Schema.validate(List.duplicate(1, max_resolutions + 1), array_ref_schema)

    # A cyclic schema whose per-level branching multiplies at runtime stops at the resolution cap.
    cyclic_branching = %{
      "$defs" => %{
        "node" => %{
          "type" => "object",
          "properties" => %{
            "next" => %{"allOf" => [%{"$ref" => "#/$defs/node"}, %{"$ref" => "#/$defs/node"}]}
          }
        }
      },
      "$ref" => "#/$defs/node"
    }

    assert :ok = Schema.validate_schema(cyclic_branching)

    nested_input = Enum.reduce(1..20, %{}, fn _, acc -> %{"next" => acc} end)
    assert {:error, :ref_resolution_limit} = Schema.validate(nested_input, cyclic_branching)
  end
end

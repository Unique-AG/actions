# Turns one apiextensions.k8s.io/v1 CRD (JSON) into kubeconform schemas in the catalog's style:
# objects with properties reject unknown fields, the root and partial allOf/anyOf/oneOf/not clauses stay open.
def schema($close):
  if type != "object" then . else
    (if (.properties | type) == "object" then .properties |= map_values(schema(true)) else . end)
    | (if (.patternProperties | type) == "object" then .patternProperties |= map_values(schema(true)) else . end)
    | (if (.additionalProperties | type) == "object" then .additionalProperties |= schema(true) else . end)
    | (if (.items | type) == "object" then .items |= schema(true)
       elif (.items | type) == "array" then .items |= map(schema(true)) else . end)
    | reduce ("allOf", "anyOf", "oneOf") as $k (.;
        if (.[$k] | type) == "array" then .[$k] |= map(schema(false)) else . end)
    | (if (.not | type) == "object" then .not |= schema(false) else . end)
    # IntOrString: an extra allOf clause, as Kubernetes does, so an existing anyOf still constrains.
    | (if (.["x-kubernetes-int-or-string"] // false) then
         del(.type)
         | .allOf = ((.allOf // []) + [{anyOf: ([{type: "integer"}, {type: "string"}]
             + (if (.nullable // false) then [{type: "null"}] else [] end))}])
       else . end)
    | (if (.nullable // false) and (.type | type) == "string" then .type = [.type, "null"] else . end)
    | (if $close and (.properties | type) == "object" and (.additionalProperties == null)
          and ((.["x-kubernetes-preserve-unknown-fields"] // false) | not)
       then .additionalProperties = false else . end)
  end;
# Emits {type: "schema", path, schema} per served version, {type: "unserved", path} per unserved one,
# and {type: "error", message} for a CRD with $ref, which Kubernetes rejects and kubeconform could fetch.
select(.apiVersion == "apiextensions.k8s.io/v1" and .kind == "CustomResourceDefinition"
  and (.spec.group | type) == "string" and (.spec.names.kind | type) == "string")
| . as $crd | .spec as $s
| if ([.. | objects | select(has("$ref"))] | length) > 0 then
    {type: "error", message: "CRD \($crd.metadata.name) uses $ref, which Kubernetes does not allow in CRD schemas"}
  else
    $s.versions[]?
    | {path: "\($s.group)/\($s.names.kind | ascii_downcase)_\(.name).json"} as $p
    | if .served != true then $p + {type: "unserved"}
      elif .schema.openAPIV3Schema != null then $p + {type: "schema", schema: (.schema.openAPIV3Schema | schema(false))}
      else empty end
  end

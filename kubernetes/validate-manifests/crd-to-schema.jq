# Turns one CustomResourceDefinition (JSON) into kubeconform schemas, one per served version, in the
# CRDs catalog's style: objects that declare properties reject unknown fields, the root stays open.
# Recurses only through schema keywords, so literals (enum, default) are kept as they are.
# $close: whether an object with properties gets additionalProperties: false. Partial clauses of
# allOf/anyOf/oneOf/not stay open, since the parent schema already closes the object.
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
select(.kind == "CustomResourceDefinition" and (.spec.group | type) == "string" and (.spec.names.kind | type) == "string")
| .spec as $s
| $s.versions[]?
| select(.served == true and .schema.openAPIV3Schema != null)
| {path: "\($s.group)/\($s.names.kind | ascii_downcase)_\(.name).json",
   schema: (.schema.openAPIV3Schema | schema(false))}

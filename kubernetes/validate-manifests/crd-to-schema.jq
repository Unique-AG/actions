# Turns one CustomResourceDefinition (JSON) into kubeconform schemas, one per served version, in the
# CRDs catalog's style: nested objects with properties reject unknown fields, the root stays open.
def strict:
  if type == "object" then
    with_entries(.value |= strict)
    | if (.["x-kubernetes-int-or-string"] // false) then
        del(.type) | . + {anyOf: [{type: "integer"}, {type: "string"}]}
      else . end
    | if (.nullable // false) and (.type | type) == "string" then .type = [.type, "null"] else . end
    | if (.properties != null) and (.additionalProperties == null)
         and ((.["x-kubernetes-preserve-unknown-fields"] // false) | not)
      then .additionalProperties = false else . end
  elif type == "array" then map(strict)
  else . end;
select(.kind == "CustomResourceDefinition" and (.spec.group | type) == "string" and (.spec.names.kind | type) == "string")
| .spec as $s
| $s.versions[]?
| select(.schema.openAPIV3Schema != null)
| {path: "\($s.group)/\($s.names.kind | ascii_downcase)_\(.name).json",
   schema: (.schema.openAPIV3Schema | strict | del(.additionalProperties))}

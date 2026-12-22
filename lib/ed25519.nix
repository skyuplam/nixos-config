# Returns the base64 payload of a single-line `ssh-ed25519` public key, or null.
#
# The payload is the SSH wire encoding of "ssh-ed25519" and a 32-byte key. The
# key's length field fixes the top two bits of the character that follows the
# constant prefix, hence `[A-P]`.
key: let
  match = builtins.match "ssh-ed25519 (AAAAC3NzaC1lZDI1NTE5AAAAI[A-P][A-Za-z0-9+/]{42})([ \t]+[^\r\n]*)?" key;
in
  if builtins.isString key && match != null
  then builtins.elemAt match 0
  else null

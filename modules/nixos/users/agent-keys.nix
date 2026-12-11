# The fleet `agent` identity's ssh public key (amy's
# ~/.ssh/id_ed25519_github1.pub, the key sbox mounts into sandboxes), the one
# registry for it. ../agent-user.nix authorizes it for the `agent` account on
# every machine and machines/vit/agent-root-key.nix for vit's root (from=amy);
# som's container slots (machines/som/configuration.nix
# deployKeys) and edi's git user take it from here too.
"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM7ptVA/R16UvtWJD3VfJUWdEL2nzonoFRz2Na6lg+UU agent@amy"

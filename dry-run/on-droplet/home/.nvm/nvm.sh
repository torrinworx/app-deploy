# The droplet's nvm, played: `nvm use` is logged and changes nothing.
nvm() { printf 'nvm %s\n' "$*" >> "$DRY_RUN_LOG"; }

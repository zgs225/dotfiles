-- Pin NvChad base46/ui to v3.0 while keeping the core NvChad plugin on v2.5.
-- Lazy merges the branch with the upstream specs of the same name.
return {
  { "nvchad/base46", branch = "v3.0" },
  { "nvchad/ui", branch = "v3.0" },
}

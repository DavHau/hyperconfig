# Ollama LLM server using the Vulkan build.
{pkgs, ...}: {
  services.ollama.enable = true;
  services.ollama.package = pkgs.ollama-vulkan;
}

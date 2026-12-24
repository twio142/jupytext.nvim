local M = {}

function M.check()
  vim.health.start "jupytext.nvim"
  vim.fn.system "jupytext --version"

  if vim.v.shell_error == 0 then
    vim.health.ok "Jupytext is available"
  else
    vim.health.error("Jupytext is not available", "Install jupytext via `pip install jupytext`")
  end

  vim.fn.system "jupyter nbconvert --version"

  if vim.v.shell_error == 0 then
    vim.health.ok "jupyter nbconvert is available"
  else
    vim.health.warn(
      "jupyter nbconvert is not available, :JupytextPreview won't work",
      "Install it via `pip install nbconvert`"
    )
  end
end

return M

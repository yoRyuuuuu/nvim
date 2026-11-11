return {
  {
    "neovim/nvim-lspconfig",
    event = { "BufReadPre", "BufNewFile" },
    dependencies = { "b0o/SchemaStore.nvim" },
    config = function()
      local lsp_policy = {
        max_filesize_bytes = 1024 * 1024,
        excluded_dir_names = {
          [".git"] = true,
          [".next"] = true,
          [".terraform"] = true,
          ["_build"] = true,
          ["build"] = true,
          ["coverage"] = true,
          ["deps"] = true,
          ["dist"] = true,
          ["node_modules"] = true,
          ["target"] = true,
          ["vendor"] = true,
        },
      }

      local server_root_markers = {
        gopls = { "go.work", "go.mod" },
        golangci_lint_ls = { "go.work", "go.mod" },
        terraformls = { ".terraform", ".git" },
        tsp_server = { "tspconfig.yaml", ".git" },
        buf_ls = { "buf.yaml", ".git" },
        jsonls = { ".git" },
        yamlls = { "taskfile.yaml", "Taskfile.yml", ".git" },
        lua_ls = { ".luarc.json", ".luarc.jsonc", "stylua.toml", ".git" },
      }

      local function normalize_path(path)
        if not path or path == "" then
          return nil
        end

        local normalized = vim.fs.normalize(path)
        if normalized == "" or normalized:match("^%w+://") then
          return nil
        end

        return normalized
      end

      local function resolve_buf_path(buf)
        local bufname
        if type(buf) == "number" then
          if not vim.api.nvim_buf_is_valid(buf) then
            return nil
          end
          if vim.bo[buf].buftype ~= "" then
            return nil
          end
          bufname = vim.api.nvim_buf_get_name(buf)
        else
          bufname = buf
        end

        return normalize_path(bufname)
      end

      local function is_excluded_path(path)
        local normalized = path:gsub("\\", "/")
        for dir_name, _ in pairs(lsp_policy.excluded_dir_names) do
          local suffix = "/" .. dir_name
          if normalized:find(suffix .. "/", 1, true) or normalized:sub(-#suffix) == suffix then
            return true
          end
        end
        return false
      end

      local function is_lsp_target(buf, path)
        local file_path = normalize_path(path) or resolve_buf_path(buf)
        if not file_path then
          return false
        end
        if vim.fn.filereadable(file_path) == 0 then
          return false
        end
        if is_excluded_path(file_path) then
          return false
        end

        local stat = vim.uv.fs_stat(file_path)
        if not stat or stat.type ~= "file" then
          return false
        end
        if stat.size and stat.size > lsp_policy.max_filesize_bytes then
          return false
        end

        return true
      end

      local function find_marked_root(path, markers)
        local file_path = normalize_path(path)
        if not file_path then
          return nil
        end

        local dirname = vim.fs.dirname(file_path)
        if not dirname then
          return nil
        end

        local found = vim.fs.find(markers, {
          path = dirname,
          upward = true,
        })
        if #found == 0 then
          return nil
        end

        return vim.fs.dirname(found[1])
      end

      local function build_root_dir(markers)
        return function(buf, on_dir)
          local file_path = resolve_buf_path(buf)
          if not is_lsp_target(buf, file_path) then
            return nil
          end

          local root = find_marked_root(file_path, markers)
          if on_dir then
            if root then
              on_dir(root)
            end
            return nil
          end

          return root
        end
      end

      -- Umbrella apps nest mix.exs files; treat the second one found upward
      -- (if any) as the umbrella root, matching lspconfig's expert default.
      local function expert_root_dir(buf, on_dir)
        local file_path = resolve_buf_path(buf)
        if not is_lsp_target(buf, file_path) then
          return
        end

        local matches = vim.fs.find({ "mix.exs" }, {
          path = vim.fs.dirname(file_path),
          upward = true,
          limit = 2,
        })
        local mix_file = matches[2] or matches[1]
        if mix_file then
          on_dir(vim.fs.dirname(mix_file))
        end
      end

      local function with_lsp_target(root_dir)
        return function(buf, on_dir)
          if is_lsp_target(buf) then
            root_dir(buf, on_dir)
          end
        end
      end

      local function disable_formatting_capabilities(client)
        client.server_capabilities.documentFormattingProvider = false
        client.server_capabilities.documentRangeFormattingProvider = false
      end

      -- Insert an `if err != nil { return <zero-values...> }` block for the
      -- error on the cursor line, with return values matching the enclosing
      -- function's signature. Runs against a temp copy of the buffer so
      -- unsaved edits are picked up too.
      local function insert_error_handling()
        if vim.fn.executable("iferr") == 0 then
          vim.notify("iferr not found on PATH", vim.log.levels.ERROR, { title = "iferr" })
          return
        end

        local bufnr = vim.api.nvim_get_current_buf()
        local lnum = vim.api.nvim_win_get_cursor(0)[1]
        local lines_before = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)

        local tmpfile = vim.fn.tempname() .. ".go"
        vim.fn.writefile(lines_before, tmpfile)

        local result = vim.system({ "iferr", "-file", tmpfile, "-line", tostring(lnum) }, { text = true }):wait()
        os.remove(tmpfile)

        if result.code ~= 0 then
          vim.notify(vim.trim(result.stderr or "iferr failed"), vim.log.levels.ERROR, { title = "iferr" })
          return
        end

        local new_lines = vim.split(result.stdout, "\n", { trimempty = false })
        if new_lines[#new_lines] == "" then
          table.remove(new_lines)
        end

        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, new_lines)

        local inserted = #new_lines - #lines_before
        local target_line = inserted > 0 and (lnum + 1) or lnum
        target_line = math.min(math.max(target_line, 1), #new_lines)
        vim.api.nvim_win_set_cursor(0, { target_line, 0 })
      end

      local required_tool_commands = {
        "gopls",
        "golangci-lint",
        "golangci-lint-langserver",
        "goimports",
        "iferr",
        "tsc",
        "vscode-eslint-language-server",
        "vscode-json-language-server",
        "yaml-language-server",
        "buf",
        "tailwindcss-language-server",
        "lua-language-server",
        "stylua",
        "terraform-ls",
        "tsp-server",
        "rust-analyzer",
        "rustfmt",
        "expert",
        "mix",
      }
      local missing_tool_commands = {}
      for _, command_name in ipairs(required_tool_commands) do
        if vim.fn.executable(command_name) == 0 then
          table.insert(missing_tool_commands, command_name)
        end
      end
      if #missing_tool_commands > 0 then
        vim.schedule(function()
          vim.notify("Missing external tools: " .. table.concat(missing_tool_commands, ", "), vim.log.levels.WARN, {
            title = "Tooling Check",
          })
        end)
      end

      -- Let buf_ls handle Buf config files; keep YAML highlighting for them.
      vim.filetype.add({
        filename = {
          ["buf.yaml"] = "buf-config",
          ["buf.gen.yaml"] = "buf-config",
          ["buf.policy.yaml"] = "buf-config",
          ["buf.lock"] = "buf-config",
        },
      })
      vim.treesitter.language.register("yaml", "buf-config")

      local capabilities = vim.lsp.protocol.make_client_capabilities()
      local ok, blink = pcall(require, "blink.cmp")
      if ok and type(blink.get_lsp_capabilities) == "function" then
        capabilities = blink.get_lsp_capabilities(capabilities)
      end

      local tsc_defaults = vim.lsp.config.tsc

      local lsp_servers = {
        expert = {
          root_dir = expert_root_dir,
          on_attach = function(client)
            -- Formatting goes through conform's `mix format`.
            disable_formatting_capabilities(client)
          end,
        },
        gopls = {
          root_dir = build_root_dir(server_root_markers.gopls),
          on_attach = function(client, bufnr)
            -- Prefer Tree-sitter highlights over gopls semantic tokens.
            client.server_capabilities.semanticTokensProvider = nil

            vim.keymap.set("n", "<leader>ie", insert_error_handling, {
              buffer = bufnr,
              desc = "Insert error handling (iferr)",
            })
          end,
        },
        golangci_lint_ls = {
          root_dir = build_root_dir(server_root_markers.golangci_lint_ls),
          init_options = {
            command = { "golangci-lint", "run", "--output.json.path=stdout", "--show-stats=false" },
          },
        },
        terraformls = {
          root_dir = build_root_dir(server_root_markers.terraformls),
          on_attach = function(client)
            -- terraform-ls semantic tokens can conflict with Tree-sitter highlighting.
            client.server_capabilities.semanticTokensProvider = nil
          end,
        },
        tsc = {
          -- Take cmd from the same load of lsp/tsc.lua as root_dir.
          -- A separately loaded cmd misses root_dir's binary cache and always runs tsc from PATH.
          cmd = tsc_defaults.cmd,
          root_dir = with_lsp_target(tsc_defaults.root_dir),
          on_attach = function(client)
            disable_formatting_capabilities(client)
          end,
        },
        eslint = {
          root_dir = with_lsp_target(vim.lsp.config.eslint.root_dir),
        },
        jsonls = {
          root_dir = build_root_dir(server_root_markers.jsonls),
          settings = {
            json = {
              schemas = require("schemastore").json.schemas(),
              validate = { enable = true },
            },
          },
        },
        yamlls = {
          root_dir = build_root_dir(server_root_markers.yamlls),
          settings = {
            yaml = {
              schemaStore = { enable = false, url = "" },
              schemas = require("schemastore").yaml.schemas(),
              validate = true,
            },
          },
        },
        buf_ls = {
          root_dir = build_root_dir(server_root_markers.buf_ls),
        },
        tailwindcss = {
          root_dir = with_lsp_target(vim.lsp.config.tailwindcss.root_dir),
        },
        tsp_server = {
          root_dir = build_root_dir(server_root_markers.tsp_server),
        },
        lua_ls = {
          root_dir = build_root_dir(server_root_markers.lua_ls),
          settings = {
            Lua = {
              diagnostics = { globals = { "vim" } },
              workspace = { checkThirdParty = false },
              telemetry = { enable = false },
            },
          },
        },
      }

      local server_names = vim.tbl_keys(lsp_servers)
      table.sort(server_names)
      for _, server_name in ipairs(server_names) do
        local server_opts = vim.tbl_deep_extend("force", {
          capabilities = capabilities,
          single_file_support = false,
        }, lsp_servers[server_name])
        vim.lsp.config(server_name, server_opts)
      end
      vim.lsp.enable(server_names)

      vim.diagnostic.config({
        update_in_insert = false,
        virtual_text = true,
        severity_sort = true,
        signs = {
          text = {
            [vim.diagnostic.severity.ERROR] = "󰅚 ",
            [vim.diagnostic.severity.WARN] = "󰀪 ",
            [vim.diagnostic.severity.HINT] = "󰌶 ",
            [vim.diagnostic.severity.INFO] = " ",
          },
          linehl = {
            [vim.diagnostic.severity.ERROR] = "DiagnosticErrorLine",
            [vim.diagnostic.severity.WARN] = "DiagnosticWarnLine",
            [vim.diagnostic.severity.HINT] = "DiagnosticHintLine",
            [vim.diagnostic.severity.INFO] = "DiagnosticInfoLine",
          },
        },
      })
    end,
  },
}

module RedmineNotebookPreview
  module NbconvertService

    CONVERSION_TIMEOUT = 60 # seconds
    ERROR_MAX_BYTES = 10_240 # 10 KB
    MAX_NOTEBOOK_SIZE = 50 * 1024 * 1024 # 50 MB
    LOCALIZED_ERRORS = %w[missing_jupyter oversized_notebook timeout unknown_conversion].freeze

    # Converts a .ipynb file to an HTML fragment and stores it in the cache.
    # Returns:
    #   :ok     if conversion succeeded
    #   :error  if conversion failed (error message written to .error file)
    def self.convert(attachment)
      return unless notebook?(attachment)

      ipynb_path   = attachment.diskfile
      cache_path   = html_cache_path(attachment.id)
      error_path   = error_cache_path(attachment.id)
      dynamic_path = dynamic_marker_path(attachment.id)

      # Clean up any previous cache entries for this attachment
      FileUtils.rm_f([cache_path, error_path, dynamic_path])

      # Ensure cache directory exists
      FileUtils.mkdir_p(cache_dir)

      jupyter_bin = setting('jupyter_bin')

      unless File.executable?(jupyter_bin)
        write_localized_error(error_path, 'missing_jupyter', path: jupyter_bin)
        return :error
      end

      if File.size(ipynb_path) > MAX_NOTEBOOK_SIZE
        write_localized_error(error_path, 'oversized_notebook', size: MAX_NOTEBOOK_SIZE / 1024 / 1024)
        return :error
      end

      stdout, stderr, timed_out = run_nbconvert(jupyter_bin, ipynb_path)

      if timed_out
        write_localized_error(error_path, 'timeout', seconds: CONVERSION_TIMEOUT)
        return :error
      end

      stdout = normalize_image_data_uris(stdout) if stdout.present?

      if stdout.present?
        if notebook_has_javascript?(ipynb_path)
          # Dynamic notebook: cache raw HTML and write marker file
          File.write(cache_path, stdout, encoding: 'utf-8')
          FileUtils.touch(dynamic_path)
        else
          # Static notebook: sanitize before caching
          File.write(cache_path, sanitize_html(stdout), encoding: 'utf-8')
        end
        :ok
      else
        if stderr.present?
          write_error(error_path, stderr)
        else
          write_localized_error(error_path, 'unknown_conversion')
        end
        :error
      end

    rescue => e
      write_error(error_path, e.message)
      :error
    end

    # Removes cached files for a given attachment id
    def self.purge(attachment_id)
      FileUtils.rm_f([html_cache_path(attachment_id), error_cache_path(attachment_id), dynamic_marker_path(attachment_id)])
    end

    # Removes all cached files
    def self.purge_all
      FileUtils.rm_f(Dir.glob(File.join(cache_dir, '*.html')))
      FileUtils.rm_f(Dir.glob(File.join(cache_dir, '*.error')))
      FileUtils.rm_f(Dir.glob(File.join(cache_dir, '*.dynamic')))
    end

    # Returns the cached HTML content or nil
    def self.cached_html(attachment_id)
      path = html_cache_path(attachment_id)
      File.read(path) if File.exist?(path)
    end

    # Returns the cached error message or nil
    def self.cached_error(attachment_id)
      path = error_cache_path(attachment_id)
      return unless File.exist?(path)

      cached = File.read(path)
      return cached unless cached.start_with?("notebook-preview-i18n\n")

      error = JSON.parse(cached.lines.drop(1).join, symbolize_names: true)
      return cached unless LOCALIZED_ERRORS.include?(error[:code])

      I18n.t("redmine_notebook_preview_error_#{error[:code]}", **error.fetch(:values))
    rescue JSON::ParserError
      cached
    end

    # Returns :ok, :error or :none depending on cache state
    def self.cache_status(attachment_id)
      if File.exist?(html_cache_path(attachment_id))
        :ok
      elsif File.exist?(error_cache_path(attachment_id))
        :error
      else
        :none
      end
    end

    # Returns true if the cached preview is from a dynamic notebook
    def self.notebook_dynamic?(attachment_id)
      File.exist?(dynamic_marker_path(attachment_id))
    end

    def self.notebook?(attachment)
      attachment.filename.to_s.end_with?('.ipynb')
    end

    private

    # Inspects the raw notebook JSON for JavaScript content.
    # Checks:
    #   - cell outputs with mime type application/javascript
    #   - cell outputs with text/html containing <script> tags
    #   - code cells with %%javascript magic or IPython Javascript display calls
    def self.notebook_has_javascript?(ipynb_path)
      notebook = JSON.parse(File.read(ipynb_path, encoding: 'utf-8'))
      cells = notebook['cells'] || []

      cells.any? do |cell|
        source = Array(cell['source']).join

        # %%javascript magic or IPython Javascript() display call
        next true if source.match?(/\A\s*%%javascript/i)
        next true if source.match?(/Javascript\s*\(/i)

        # Walk cell outputs for JS mime types or HTML with scripts
        outputs = cell['outputs'] || []
        outputs.any? do |output|
          data = output['data'] || {}
          next true if data.key?('application/javascript')

          html_output = Array(data['text/html']).join
          html_output.match?(/<script/i)
        end
      end

    rescue JSON::ParserError
      # If the notebook JSON is malformed we can't classify it safely,
      # so treat it as dynamic to avoid rendering unsanitized content
      true
    end

    # Sanitizes nbconvert HTML output, stripping JavaScript while preserving
    # all structural, presentational and styling content.
    def self.sanitize_html(html)
      scrubber = Loofah::Scrubber.new do |node|
        # Remove <script> tags entirely
        if node.name == 'script'
          node.remove
          next
        end

        # Remove on* event attributes and javascript: hrefs from all elements
        node.attribute_nodes.each do |attr|
          if attr.name.start_with?('on')
            attr.remove
          elsif %w[href src action].include?(attr.name) && attr.value.to_s.strip.downcase.start_with?('javascript:')
            attr.remove
          end
        end
      end

      Loofah.fragment(html).scrub!(scrubber).to_s
    end

    # Adapts cached notebook HTML to static exports (PDF, ODT, DOCX): drops the
    # heading anchor links and replaces LaTeX formulas with images. Falls back
    # to the unchanged HTML if rendering is unavailable (the Python environment
    # needs matplotlib, see readme).
    def self.prepare_for_export(html)
      html = strip_anchor_links(html)
      RedmineCbotsLatex::LatexRenderer.render_html(html, python_bin: latex_python_bin, cache_dir: cache_dir)
    rescue StandardError => e
      Rails.logger.warn("redmine_notebook_preview: export preparation failed: #{e.message}")
      html
    end

    # nbconvert adds a pilcrow link after every heading; useless in a document.
    # The web view hides them with CSS instead (see docs/notes/anchor-links.md)
    def self.strip_anchor_links(html)
      return html unless html.include?('anchor-link')

      fragment = Nokogiri::HTML5.fragment(html)
      fragment.css('a.anchor-link').remove
      fragment.to_html
    end

    # Python interpreter of the same virtualenv as the jupyter binary
    def self.latex_python_bin
      File.join(File.dirname(setting('jupyter_bin').to_s), 'python')
    end

    # nbconvert leaves a trailing newline inside image data URIs, which HTML
    # serialisation later writes as %0A (data:image/png;base64,...%0A). That is
    # not valid base64, and report exporters that only accept plain base64 data
    # URIs then reject the image. Strip it before the HTML is sanitised/cached.
    def self.normalize_image_data_uris(html)
      html.gsub(%r{(data:image/[a-z0-9.+-]+;base64,)([^"']*)}i) do
        "#{Regexp.last_match(1)}#{Regexp.last_match(2).gsub(/%0[AD]|\s/i, '')}"
      end
    end

    def self.cache_dir
      setting('cache_dir')
    end

    def self.html_cache_path(attachment_id)
      File.join(cache_dir, "#{attachment_id}.html")
    end

    def self.error_cache_path(attachment_id)
      File.join(cache_dir, "#{attachment_id}.error")
    end

    def self.dynamic_marker_path(attachment_id)
      File.join(cache_dir, "#{attachment_id}.dynamic")
    end

    def self.setting(key)
      Setting.plugin_redmine_notebook_preview[key]
    end

    def self.write_error(path, message)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, message.to_s.byteslice(0, ERROR_MAX_BYTES))
    end

    def self.write_localized_error(path, code, **values)
      write_error(path, "notebook-preview-i18n\n#{JSON.generate(code: code, values: values)}")
    end


    # Runs nbconvert with a timeout.
    # Returns [stdout, stderr, timed_out]
    def self.run_nbconvert(jupyter_bin, ipynb_path)
      stdout = ''.dup
      stderr = ''.dup
      timed_out = false

      Open3.popen3(
        { 'PYTHONIOENCODING' => 'utf-8' },
        jupyter_bin,
        'nbconvert',
        '--to', 'html',
        '--template', 'basic',
        '--stdin',
        '--stdout'
      ) do |stdin, out, err, wait_thr|
        pid = wait_thr.pid

        # Write notebook JSON to stdin and close it
        begin
          stdin.write(File.read(ipynb_path, encoding: 'utf-8'))
        ensure
          stdin.close
        end

        # Read stdout and stderr in background threads to avoid deadlock
        stdout_thread = Thread.new { out.read }
        stderr_thread = Thread.new { err.read }

        # Wait for process with timeout
        unless wait_thr.join(CONVERSION_TIMEOUT)
          timed_out = true
          begin
            Process.kill('TERM', pid)
            sleep 2
            Process.kill('KILL', pid) rescue nil
          rescue Errno::ESRCH
            # Process already gone
          end
        end

        stdout = stdout_thread.value
        stderr = stderr_thread.value
      end

      [stdout, stderr, timed_out]
    end

  end
end

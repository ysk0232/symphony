defmodule SymphonyElixirWeb.StaticAssets do
  @moduledoc false

  @dashboard_css_path Path.expand("../../priv/static/dashboard.css", __DIR__)
  @dashboard_js_path Path.expand("../../priv/static/dashboard.js", __DIR__)
  @phoenix_html_js_path Application.app_dir(:phoenix_html, "priv/static/phoenix_html.js")
  @phoenix_js_path Application.app_dir(:phoenix, "priv/static/phoenix.js")
  @phoenix_live_view_js_path Application.app_dir(
                               :phoenix_live_view,
                               "priv/static/phoenix_live_view.js"
                             )

  @external_resource @dashboard_css_path
  @external_resource @dashboard_js_path
  @external_resource @phoenix_html_js_path
  @external_resource @phoenix_js_path
  @external_resource @phoenix_live_view_js_path

  @dashboard_css File.read!(@dashboard_css_path)
  @dashboard_js File.read!(@dashboard_js_path)
  @phoenix_html_js File.read!(@phoenix_html_js_path)
  @phoenix_js File.read!(@phoenix_js_path)
  @phoenix_live_view_js File.read!(@phoenix_live_view_js_path)

  @assets %{
    "/dashboard.css" => {"text/css", @dashboard_css},
    "/dashboard.js" => {"application/javascript", @dashboard_js},
    "/vendor/phoenix_html/phoenix_html.js" => {"application/javascript", @phoenix_html_js},
    "/vendor/phoenix/phoenix.js" => {"application/javascript", @phoenix_js},
    "/vendor/phoenix_live_view/phoenix_live_view.js" => {"application/javascript", @phoenix_live_view_js}
  }

  @asset_digests Map.new(@assets, fn {path, {_content_type, body}} ->
                   digest =
                     :sha256
                     |> :crypto.hash(body)
                     |> Base.url_encode64(padding: false)
                     |> binary_part(0, 12)

                   {path, digest}
                 end)

  @spec asset_path(String.t()) :: String.t()
  def asset_path(path) when is_binary(path) do
    case Map.fetch(@asset_digests, path) do
      {:ok, digest} -> "#{path}?v=#{digest}"
      :error -> path
    end
  end

  @spec fetch(String.t()) :: {:ok, String.t(), binary()} | :error
  def fetch(path) when is_binary(path) do
    case Map.fetch(@assets, path) do
      {:ok, {content_type, body}} -> {:ok, content_type, body}
      :error -> :error
    end
  end
end

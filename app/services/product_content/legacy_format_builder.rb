require "erb"

module ProductContent
  class LegacyFormatBuilder

    def initialize(product)
      @product = product
      @spec = product.specifications || {}
    end

    def product_type
      @product.category.to_s.strip.titleize
    end

    def description_html(title)

      rows = [
        ["Stock Number", @product.stock_no],
        ["Subitem", @spec["subitem"]],
        ["Category", @product.category.to_s.upcase],
        ["Jewelry Type", @spec["jewelry_type"]],
        ["Metal Type", @product.metal],
        ["Shape", @spec["shape"]],
        ["Color", @spec["color"]],
        ["Clarity", @spec["clarity"]],
        ["Diamond Pieces", @spec["diamond_pieces"]],
        ["Diamond Weight", @spec["diamond_weight"]],
        ["Gross Weight", @spec["gross_weight"]],
        ["Size", @spec["size"]],
        ["Setting", @spec["setting"]]
      ]

      cells = rows.filter_map do |label, value|
        next if value.blank?

        "<tr>" \
          "<td><strong>#{escape(label)}</strong></td>" \
          "<td>#{escape(value)}</td>" \
        "</tr>"
      end.join

      "<p>#{escape(title)}</p>" \
      "<table><tbody>#{cells}</tbody></table>"
    end

    def tags(title)

      growth_method = @spec["growth_method"]
        .to_s[/\b(?:HPHT|CVD)\b/i]

      growth_method ||= title
        .to_s[/\b(?:HPHT|CVD)\b/i]

      [
        @spec["shape"].to_s.upcase,
        product_type,
        growth_method.to_s.upcase,
        @spec["jewelry_type"].to_s.titleize,
        @product.metal.to_s.upcase
      ].map(&:strip)
       .reject(&:blank?)
       .uniq

    end

    private

    def escape(value)
      ERB::Util.html_escape(value.to_s)
    end

  end
end
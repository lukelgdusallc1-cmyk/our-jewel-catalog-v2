require "net/http"
require "uri"

module Shopify
  class ProductPublisher

    class PublishError < StandardError; end

    def initialize(session:, settings: CatalogSetting.current)

      raise PublishError, "Shopify session missing" if session.nil?

      @client = ShopifyAPI::Clients::Graphql::Admin.new(
        session: session
      )

      @settings = settings

      @builder = Sync::PushPreviewBuilder.new(
        settings: settings
      )

    end

    def publish!(supplier_product)

      preview = @builder.build(supplier_product)

      sku = preview[:stock_no].to_s.strip
      title = preview[:title].to_s.strip
      price = preview[:price]

      raise PublishError, "SKU is missing" if sku.blank?
      raise PublishError, "Title is missing for #{sku}" if title.blank?
      raise PublishError, "Price is missing for #{sku}" if price.nil?
      raise PublishError, "Invalid price for #{sku}" if price.to_d < 0

      # Protect existing Shopify products.

      if sku_exists?(sku)

        return {
          status: "skipped",
          sku: sku,
          message: "SKU already exists in Shopify"
        }

      end

      if supplier_product.specifications.blank?

        raise PublishError,
              "No jewelry specifications for #{sku}; fetch supplier data again"

      end

      product_id = nil

      begin

        product = create_product(preview)

        product_id = product.fetch("id")

        variant = product.fetch("variants")
                         .fetch("nodes")
                         .first

        raise PublishError, "Default variant missing" unless variant

        updated_variant = update_variant(
          product_id: product_id,
          variant_id: variant.fetch("id"),
          preview: preview
        )

        inventory_item = updated_variant.fetch("inventoryItem")

        unless inventory_item["tracked"]
          raise PublishError, "Inventory tracking was not enabled"
        end

        inventory_item_id = inventory_item.fetch("id")

        quantity = preview[:inventory].to_i

        raise PublishError,
              "Invalid inventory quantity" if quantity.negative?

        set_inventory(
          inventory_item_id: inventory_item_id,
          quantity: quantity
        )

        activate_product(product_id)

        {
          status: "created",
          sku: sku,
          product_id: product_id,
          message: "Product created successfully"
        }

      rescue StandardError => e

        Rails.logger.error(
          "Shopify publish failed for #{sku}: " \
          "#{e.class}: #{e.message}"
        )

        # Incomplete products remain in Draft status.

        raise PublishError,
              "#{e.message}" +
              (product_id ? " (Product ID: #{product_id})" : "")

      end

    end

    private

    # ========================================
    # GRAPHQL API
    # ========================================

    def graphql(query, variables = {})

      response = @client.query(
        query: query,
        variables: variables
      )

      body = response.body

      if body["errors"].present?

        messages = body["errors"].map do |error|
          error["message"]
        end

        raise PublishError, messages.join("; ")

      end

      body.fetch("data")

    end

    def mutation_result(data, key)

      result = data.fetch(key)

      errors = result["userErrors"] || []

      if errors.any?

        message = errors.map do |error|
          error["message"]
        end.join("; ")

        raise PublishError, message

      end

      result

    end

    # ========================================
    # DUPLICATE SKU CHECK
    # ========================================

    def sku_exists?(sku)

      query = <<~GRAPHQL
        query($search: String!) {
          productVariants(first: 10, query: $search) {
            nodes {
              id
              sku
            }
          }
        }
      GRAPHQL

      escaped_sku = sku.gsub(/["\\]/) do |character|
        "\\#{character}"
      end

      data = graphql(
        query,
        {
          search: "sku:\"#{escaped_sku}\""
        }
      )

      data.fetch("productVariants")
          .fetch("nodes")
          .any? do |variant|

        variant["sku"].to_s.strip.casecmp?(sku)

      end

    end

    # ========================================
    # CREATE SHOPIFY PRODUCT
    # ========================================

    def valid_supplier_image?(url)

      uri = URI.parse(url.to_s)

      return false unless uri.is_a?(URI::HTTPS)
      return false unless uri.port == 443
      return false if uri.userinfo.present?

      # Trusted supplier image domain.
      allowed_hosts = ["dna3.dnalinks.in"]

      return false unless allowed_hosts.include?(
        uri.host.to_s.downcase
      )

      request = Net::HTTP::Get.new(uri.request_uri)

      request["Range"] = "bytes=0-31"

      catch(:image_probe_result) do

        Net::HTTP.start(
          uri.host,
          uri.port,
          use_ssl: true,
          open_timeout: 5,
          read_timeout: 5
        ) do |http|

          http.request(request) do |response|

            unless [200, 206].include?(response.code.to_i)
              throw :image_probe_result, false
            end

            header = "".b

            response.read_body do |chunk|

              header << chunk.byteslice(
                0,
                16 - header.bytesize
              ).to_s.b

              if header.bytesize >= 16

                valid_image =
                  header.start_with?("\xFF\xD8\xFF".b) ||
                  header.start_with?("\x89PNG\r\n\x1A\n".b) ||
                  header.start_with?("GIF87a".b) ||
                  header.start_with?("GIF89a".b) ||
                  (
                    header.byteslice(0, 4) == "RIFF".b &&
                    header.byteslice(8, 4) == "WEBP".b
                  )

                throw :image_probe_result, valid_image

              end

            end

            false

          end

        end

      end

    rescue StandardError => e

      Rails.logger.warn(
        "Supplier image validation failed: #{e.class}"
      )

      false

    end


    def create_product(preview)

      mutation = <<~GRAPHQL
        mutation(
          $product: ProductCreateInput!,
          $media: [CreateMediaInput!]
        ) {
          productCreate(
            product: $product,
            media: $media
          ) {
            product {
              id
              status
              variants(first: 1) {
                nodes {
                  id
                  inventoryItem {
                    id
                  }
                }
              }
            }
            userErrors {
              field
              message
            }
          }
        }
      GRAPHQL

      product_input = {
        title: preview[:title],

        vendor: preview[:vendor],

        descriptionHtml: preview[:description_html],

        tags: preview[:tags],

        status: "DRAFT"
      }

      # Product Type and Collection

      if preview[:product_type].present?

        product_input[:productType] =
          preview[:product_type]

        collection_id = manual_collection_id(
          preview[:product_type]
        )

        if collection_id

          product_input[:collectionsToJoin] = [
            collection_id
          ]

        end

      end

      # Product Images

      photos = Array(preview[:photos])
        .select do |url|
          valid_supplier_image?(url)
        end
        .uniq
        .first(10)

      if photos.empty?
        raise PublishError,
              "No valid supplier images found for #{preview[:stock_no]}"
      end

      media = photos.map do |url|

        {
          originalSource: url,

          mediaContentType: "IMAGE",

          alt: preview[:title]
        }

      end

      data = graphql(
        mutation,
        {
          product: product_input,
          media: media
        }
      )

      result = mutation_result(
        data,
        "productCreate"
      )

      product = result["product"]

      unless product

        raise PublishError,
              "Shopify did not return a product"

      end

      product

    end

    # ========================================
    # FIND EXISTING COLLECTION
    # ========================================

    def manual_collection_id(title)

      @collection_ids ||= {}

      if @collection_ids.key?(title)
        return @collection_ids[title]
      end

      query = <<~GRAPHQL
        query($search: String!, $cursor: String) {
          collections(
            first: 50,
            query: $search,
            after: $cursor
          ) {
            nodes {
              id
              title
              ruleSet {
                appliedDisjunctively
              }
            }
            pageInfo {
              hasNextPage
              endCursor
            }
          }
        }
      GRAPHQL

      escaped = title.gsub(/["\\]/) do |character|
        "\\#{character}"
      end

      cursor = nil
      matches = []

      loop do

        data = graphql(
          query,
          {
            search: "title:\"#{escaped}\"",
            cursor: cursor
          }
        )

        collections = data.fetch("collections")

        matches.concat(
          collections.fetch("nodes").select do |collection|

            collection["title"]
              .to_s
              .strip
              .casecmp?(title)

          end
        )

        page_info = collections.fetch("pageInfo")

        break unless page_info["hasNextPage"]

        cursor = page_info.fetch("endCursor")

      end

      if matches.empty?

        raise PublishError,
              "No matching collection: #{title}"

      end

      if matches.size > 1

        raise PublishError,
              "Multiple collections match: #{title}"

      end

      collection = matches.first

      # Automated collections use their configured rules.
      # Only manually managed collections receive a direct assignment.

      @collection_ids[title] =
        collection["ruleSet"].nil? ?
          collection.fetch("id") : nil

    end

    # ========================================
    # UPDATE PRODUCT VARIANT
    # ========================================

    def update_variant(product_id:, variant_id:, preview:)

      mutation = <<~GRAPHQL
        mutation(
          $productId: ID!,
          $variants: [ProductVariantsBulkInput!]!
        ) {
          productVariantsBulkUpdate(
            productId: $productId,
            variants: $variants
          ) {
            productVariants {
              id
              price
              inventoryItem {
                id
                sku
                tracked
              }
            }
            userErrors {
              field
              message
            }
          }
        }
      GRAPHQL

      variants = [
        {
          id: variant_id,

          price: preview[:price].to_d.to_s("F"),

          inventoryItem: {
            sku: preview[:stock_no].to_s,
            tracked: true
          }
        }
      ]

      data = graphql(
        mutation,
        {
          productId: product_id,
          variants: variants
        }
      )

      result = mutation_result(
        data,
        "productVariantsBulkUpdate"
      )

      updated_variant = result.fetch(
        "productVariants"
      ).first

      unless updated_variant

        raise PublishError,
              "Shopify variant update returned no variant"

      end

      updated_variant

    end

    # ========================================
    # REFRESH INVENTORY ITEM
    # ========================================

    def refresh_inventory_item(product_id:)

      query = <<~GRAPHQL
        query($id: ID!) {
          product(id: $id) {
            variants(first: 1) {
              nodes {
                inventoryItem {
                  id
                }
              }
            }
          }
        }
      GRAPHQL

      data = graphql(
        query,
        { id: product_id }
      )

      data.fetch("product")
          .fetch("variants")
          .fetch("nodes")
          .first
          .fetch("inventoryItem")
          .fetch("id")

    end

    # ========================================
    # FIND INVENTORY LOCATION
    # ========================================

    def location_id

      return @location_id if defined?(@location_id)

      query = <<~GRAPHQL
        query {
          locations(first: 100) {
            nodes {
              id
              name
              isActive
              fulfillsOnlineOrders
            }
          }
        }
      GRAPHQL

      data = graphql(query)

      locations = data.fetch(
        "locations"
      ).fetch("nodes")

      requested_name =
        @settings.inventory_location_label.to_s.strip

      location =

        if requested_name.present?

          locations.find do |item|

            item["name"].to_s.casecmp?(requested_name) &&
              item["isActive"]

          end

        else

          locations.find do |item|

            item["isActive"] &&
              item["fulfillsOnlineOrders"]

          end || locations.find do |item|

            item["isActive"]

          end

        end

      unless location

        raise PublishError,
              "No matching active Shopify inventory location found"

      end

      @location_id = location.fetch("id")

    end

    # ========================================
    # SET INVENTORY QUANTITY
    # ========================================

    def set_inventory(inventory_item_id:, quantity:)

      location = location_id

      activate_mutation = <<~GRAPHQL
        mutation(
          $inventoryItemId: ID!,
          $locationId: ID!
        ) {
          inventoryActivate(
            inventoryItemId: $inventoryItemId,
            locationId: $locationId
          ) {
            userErrors {
              field
              message
            }
          }
        }
      GRAPHQL

      activation = graphql(
        activate_mutation,
        {
          inventoryItemId: inventory_item_id,
          locationId: location
        }
      )

      mutation_result(
        activation,
        "inventoryActivate"
      )

      quantity_mutation = <<~GRAPHQL
        mutation($input: InventorySetQuantitiesInput!) {
          inventorySetQuantities(input: $input) {
            userErrors {
              field
              message
            }
          }
        }
      GRAPHQL

      input = {
        name: "available",

        reason: "correction",

        ignoreCompareQuantity: true,

        quantities: [
          {
            inventoryItemId: inventory_item_id,

            locationId: location,

            quantity: quantity
          }
        ]
      }

      data = graphql(
        quantity_mutation,
        {
          input: input
        }
      )

      mutation_result(
        data,
        "inventorySetQuantities"
      )

    end

    # ========================================
    # ACTIVATE PRODUCT
    # ========================================

    def activate_product(product_id)

      mutation = <<~GRAPHQL
        mutation($product: ProductUpdateInput!) {
          productUpdate(product: $product) {
            product {
              id
              status
            }
            userErrors {
              field
              message
            }
          }
        }
      GRAPHQL

      data = graphql(
        mutation,
        {
          product: {
            id: product_id,
            status: "ACTIVE"
          }
        }
      )

      mutation_result(
        data,
        "productUpdate"
      )

    end

  end
end
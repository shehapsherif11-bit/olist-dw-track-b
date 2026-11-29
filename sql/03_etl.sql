/* ETL PROCEDURES: this file only saves procedures. It loads no data.
   Safe to run again. */

/* ==================== PART 1 of 6: extract and validate ==================== */
/* ETL steps 1 and 2: EXTRACT one batch into staging, then VALIDATE it.
   Also creates the typed staging views (type conversion and text normalization). */
USE OlistDW_Project;
GO
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- Trims a city name, makes it lower case and joins repeated spaces. Wrong values are not guessed.
CREATE OR ALTER FUNCTION etl.fnCleanCity (@City NVARCHAR(100))
RETURNS NVARCHAR(100)
AS
BEGIN
    RETURN NULLIF(LOWER(TRIM(REPLACE(REPLACE(REPLACE(@City, N' ', N'<>'), N'><', N''), N'<>', N' '))), N'');
END;
GO
/* ---------- typed views: only accepted rows (RejectReason IS NULL) ---------- */
CREATE OR ALTER VIEW stg.vwOrders AS
SELECT BatchID, IsTestData,
       CONVERT(VARCHAR(64), order_id)    AS OrderID,
       CONVERT(VARCHAR(64), customer_id) AS CustomerID,
       LOWER(TRIM(order_status))         AS OrderStatus,
       TRY_CONVERT(DATETIME2(0), order_purchase_timestamp)      AS PurchaseTimestamp,
       TRY_CONVERT(DATETIME2(0), order_approved_at)             AS ApprovedAt,
       TRY_CONVERT(DATETIME2(0), order_delivered_carrier_date)  AS CarrierAt,
       TRY_CONVERT(DATETIME2(0), order_delivered_customer_date) AS DeliveredAt,
       TRY_CONVERT(DATETIME2(0), order_estimated_delivery_date) AS EstimatedAt
FROM stg.Orders
WHERE RejectReason IS NULL;
GO
CREATE OR ALTER VIEW stg.vwCustomers AS
SELECT BatchID, IsTestData,
       CONVERT(VARCHAR(64), customer_id)        AS CustomerID,
       CONVERT(VARCHAR(64), customer_unique_id) AS BusinessCustomerID,
       etl.fnCleanCity(customer_city)           AS City,
       CONVERT(VARCHAR(10), NULLIF(UPPER(TRIM(customer_state)), N'')) AS State
FROM stg.Customers
WHERE RejectReason IS NULL;
GO
CREATE OR ALTER VIEW stg.vwOrderItems AS
SELECT BatchID, IsTestData,
       CONVERT(VARCHAR(64), order_id)   AS OrderID,
       TRY_CONVERT(INT, order_item_id)  AS OrderItemID,
       CONVERT(VARCHAR(64), product_id) AS ProductID,
       CONVERT(VARCHAR(64), seller_id)  AS SellerID,
       TRY_CONVERT(DECIMAL(18,2), price)         AS ItemSalesAmount,
       TRY_CONVERT(DECIMAL(18,2), freight_value) AS FreightAmount
FROM stg.OrderItems
WHERE RejectReason IS NULL;
GO
CREATE OR ALTER VIEW stg.vwProducts AS
SELECT BatchID, IsTestData,
       CONVERT(VARCHAR(64), product_id)         AS ProductID,
       NULLIF(TRIM(product_category_name), N'') AS CategoryCode,
       TRY_CONVERT(INT, product_weight_g)       AS WeightG,
       TRY_CONVERT(INT, product_length_cm)      AS LengthCm,
       TRY_CONVERT(INT, product_height_cm)      AS HeightCm,
       TRY_CONVERT(INT, product_width_cm)       AS WidthCm
FROM stg.Products
WHERE RejectReason IS NULL;
GO
CREATE OR ALTER VIEW stg.vwSellers AS
SELECT BatchID, IsTestData,
       CONVERT(VARCHAR(64), seller_id) AS SellerID,
       etl.fnCleanCity(seller_city)    AS City,
       CONVERT(VARCHAR(10), NULLIF(UPPER(TRIM(seller_state)), N''))         AS State,
       CONVERT(VARCHAR(10), NULLIF(UPPER(TRIM(original_seller_state)), N'')) AS OriginalSellerState,
       EffectiveAt,
       CAST(IIF(ChangeSeq % 1000 = 0, 0, 1) AS BIT) AS IsExplicitChange
FROM stg.Sellers
WHERE RejectReason IS NULL;
GO
CREATE OR ALTER VIEW stg.vwCategories AS
SELECT BatchID, IsTestData,
       TRIM(product_category_name)         AS CategoryCode,
       TRIM(product_category_name_english) AS CategoryLabelEN
FROM stg.CategoryTranslation
WHERE RejectReason IS NULL;
GO
CREATE OR ALTER VIEW stg.vwPayments AS
SELECT BatchID, IsTestData, ChangeSeq,
       CONVERT(VARCHAR(64), order_id)        AS OrderID,
       TRY_CONVERT(INT, payment_sequential)  AS PaymentSequential,
       TRIM(payment_type)                    AS PaymentType,
       TRY_CONVERT(INT, payment_installments) AS Installments,
       TRY_CONVERT(DECIMAL(18,2), payment_value) AS PaymentValue
FROM stg.Payments
WHERE RejectReason IS NULL;
GO
CREATE OR ALTER VIEW stg.vwReviews AS
SELECT BatchID, IsTestData,
       CONVERT(VARCHAR(64), review_id) AS ReviewID,
       CONVERT(VARCHAR(64), order_id)  AS OrderID,
       TRY_CONVERT(INT, review_score)  AS ReviewScore,
       TRY_CONVERT(DATETIME2(0), review_creation_date)    AS CreatedAt,
       TRY_CONVERT(DATETIME2(0), review_answer_timestamp) AS AnsweredAt
FROM stg.Reviews
WHERE RejectReason IS NULL;
GO
/* =====================================================================================
   EXTRACT: copies only the records of one batch into staging.
   - Real orders: purchase date inside the batch range.
   - LAB orders: any LAB order with a change record in this batch.
   - Related records (items, customer, product, seller, category, payments, reviews)
     are copied with their latest state up to this batch.
   - LAB dimension changes in this batch are copied even without a new sale.
   ===================================================================================== */
CREATE OR ALTER PROCEDURE etl.usp_ExtractBatch @BatchID INT, @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @From DATE, @To DATE, @CopySeq INT = @BatchID * 1000;
    SELECT @From = PurchaseFrom, @To = PurchaseTo FROM etl.Batch WHERE BatchID = @BatchID;

    -- A retry starts clean.
    DELETE FROM stg.Orders              WHERE BatchID = @BatchID;
    DELETE FROM stg.OrderItems          WHERE BatchID = @BatchID;
    DELETE FROM stg.Customers           WHERE BatchID = @BatchID;
    DELETE FROM stg.Products            WHERE BatchID = @BatchID;
    DELETE FROM stg.Sellers             WHERE BatchID = @BatchID;
    DELETE FROM stg.CategoryTranslation WHERE BatchID = @BatchID;
    DELETE FROM stg.Payments            WHERE BatchID = @BatchID;
    DELETE FROM stg.Reviews             WHERE BatchID = @BatchID;

    -- Source rows with an unreadable purchase date can never match a date range: report them once.
    IF @BatchID = 1
        INSERT etl.DataIssue (RunID, BatchID, TableName, SourceKey, IssueType, Reason)
        SELECT @RunID, @BatchID, N'src.Orders', order_id, 'REJECT', N'Unreadable purchase timestamp'
        FROM src.Orders WHERE TRY_CONVERT(DATETIME2(0), order_purchase_timestamp) IS NULL;

    /* 1. Orders touched by this batch */
    CREATE TABLE #RealOrders (order_id NVARCHAR(64) NOT NULL);
    INSERT #RealOrders
    SELECT DISTINCT order_id FROM src.Orders
    WHERE TRY_CONVERT(DATETIME2(0), order_purchase_timestamp) >= @From
      AND TRY_CONVERT(DATETIME2(0), order_purchase_timestamp) <  @To;

    CREATE TABLE #LabOrders (order_id NVARCHAR(64) NOT NULL);
    INSERT #LabOrders
    SELECT order_id FROM lab.Orders     WHERE BatchID = @BatchID
    UNION SELECT order_id FROM lab.OrderItems WHERE BatchID = @BatchID
    UNION SELECT order_id FROM lab.Payments   WHERE BatchID = @BatchID
    UNION SELECT order_id FROM lab.Reviews    WHERE BatchID = @BatchID;

    /* 2. Orders */
    WITH LabLatest AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY ChangeSeq DESC) AS rn
        FROM lab.Orders WHERE BatchID <= @BatchID),
    Incoming AS (
        SELECT order_id, customer_id, order_status, order_purchase_timestamp, order_approved_at,
               order_delivered_carrier_date, order_delivered_customer_date, order_estimated_delivery_date,
               @CopySeq AS ChangeSeq, 0 AS IsTestData, CAST(NULL AS DATETIME2(0)) AS EffectiveAt
        FROM src.Orders WHERE order_id IN (SELECT order_id FROM #RealOrders)
        UNION ALL
        SELECT order_id, customer_id, order_status, order_purchase_timestamp, order_approved_at,
               order_delivered_carrier_date, order_delivered_customer_date, order_estimated_delivery_date,
               IIF(BatchID = @BatchID, ChangeSeq, @CopySeq), 1, EffectiveAt
        FROM LabLatest WHERE rn = 1 AND order_id IN (SELECT order_id FROM #LabOrders))
    INSERT stg.Orders (order_id, customer_id, order_status, order_purchase_timestamp, order_approved_at,
                       order_delivered_carrier_date, order_delivered_customer_date, order_estimated_delivery_date,
                       BatchID, ChangeSeq, DupNo, Operation, IsTestData, EffectiveAt)
    SELECT i.order_id, i.customer_id, i.order_status, i.order_purchase_timestamp, i.order_approved_at,
           i.order_delivered_carrier_date, i.order_delivered_customer_date, i.order_estimated_delivery_date,
           @BatchID, i.ChangeSeq,
           ROW_NUMBER() OVER (PARTITION BY i.order_id ORDER BY (SELECT NULL)),
           IIF(EXISTS (SELECT 1 FROM stg.Orders p WHERE p.order_id = i.order_id AND p.ChangeSeq < @CopySeq), 'update', 'insert'),
           i.IsTestData, i.EffectiveAt
    FROM Incoming i;

    /* 3. Order items. In B1 also copy items that have no parent order, so they can be rejected. */
    WITH LabLatest AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY order_id, order_item_id ORDER BY ChangeSeq DESC) AS rn
        FROM lab.OrderItems WHERE BatchID <= @BatchID),
    Incoming AS (
        SELECT s.order_id, s.order_item_id, s.product_id, s.seller_id, s.shipping_limit_date, s.price, s.freight_value,
               @CopySeq AS ChangeSeq, 0 AS IsTestData, CAST(NULL AS DATETIME2(0)) AS EffectiveAt
        FROM src.OrderItems s
        WHERE s.order_id IN (SELECT order_id FROM #RealOrders)
           OR (@BatchID = 1 AND NOT EXISTS (SELECT 1 FROM src.Orders o WHERE o.order_id = s.order_id))
        UNION ALL
        SELECT order_id, order_item_id, product_id, seller_id, shipping_limit_date, price, freight_value,
               IIF(BatchID = @BatchID, ChangeSeq, @CopySeq), 1, EffectiveAt
        FROM LabLatest WHERE rn = 1 AND order_id IN (SELECT order_id FROM #LabOrders))
    INSERT stg.OrderItems (order_id, order_item_id, product_id, seller_id, shipping_limit_date, price, freight_value,
                           BatchID, ChangeSeq, DupNo, Operation, IsTestData, EffectiveAt)
    SELECT i.order_id, i.order_item_id, i.product_id, i.seller_id, i.shipping_limit_date, i.price, i.freight_value,
           @BatchID, i.ChangeSeq,
           ROW_NUMBER() OVER (PARTITION BY i.order_id, i.order_item_id ORDER BY (SELECT NULL)),
           IIF(EXISTS (SELECT 1 FROM stg.OrderItems p WHERE p.order_id = i.order_id
                       AND p.order_item_id = i.order_item_id AND p.ChangeSeq < @CopySeq), 'update', 'insert'),
           i.IsTestData, i.EffectiveAt
    FROM Incoming i;

    /* 4. Customers of the staged orders */
    WITH LabLatest AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY customer_id ORDER BY ChangeSeq DESC) AS rn
        FROM lab.Customers WHERE BatchID <= @BatchID),
    Needed AS (SELECT customer_id FROM stg.Orders WHERE BatchID = @BatchID),
    Incoming AS (
        SELECT customer_id, customer_unique_id, customer_zip_code_prefix, customer_city, customer_state,
               @CopySeq AS ChangeSeq, 0 AS IsTestData, CAST(NULL AS DATETIME2(0)) AS EffectiveAt
        FROM src.Customers WHERE customer_id IN (SELECT customer_id FROM Needed)
        UNION ALL
        SELECT customer_id, customer_unique_id, customer_zip_code_prefix, customer_city, customer_state,
               IIF(BatchID = @BatchID, ChangeSeq, @CopySeq), 1, EffectiveAt
        FROM LabLatest WHERE rn = 1 AND (BatchID = @BatchID OR customer_id IN (SELECT customer_id FROM Needed)))
    INSERT stg.Customers (customer_id, customer_unique_id, customer_zip_code_prefix, customer_city, customer_state,
                          BatchID, ChangeSeq, DupNo, Operation, IsTestData, EffectiveAt)
    SELECT i.customer_id, i.customer_unique_id, i.customer_zip_code_prefix, i.customer_city, i.customer_state,
           @BatchID, i.ChangeSeq,
           ROW_NUMBER() OVER (PARTITION BY i.customer_id ORDER BY (SELECT NULL)),
           IIF(EXISTS (SELECT 1 FROM stg.Customers p WHERE p.customer_id = i.customer_id AND p.ChangeSeq < @CopySeq), 'update', 'insert'),
           i.IsTestData, i.EffectiveAt
    FROM Incoming i;

    /* 5. Payments of the touched orders */
    WITH LabLatest AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY order_id, payment_sequential ORDER BY ChangeSeq DESC) AS rn
        FROM lab.Payments WHERE BatchID <= @BatchID),
    Incoming AS (
        SELECT order_id, payment_sequential, payment_type, payment_installments, payment_value,
               @CopySeq AS ChangeSeq, 0 AS IsTestData, CAST(NULL AS DATETIME2(0)) AS EffectiveAt
        FROM src.Payments WHERE order_id IN (SELECT order_id FROM #RealOrders)
        UNION ALL
        SELECT order_id, payment_sequential, payment_type, payment_installments, payment_value,
               IIF(BatchID = @BatchID, ChangeSeq, @CopySeq), 1, EffectiveAt
        FROM LabLatest WHERE rn = 1 AND order_id IN (SELECT order_id FROM #LabOrders))
    INSERT stg.Payments (order_id, payment_sequential, payment_type, payment_installments, payment_value,
                         BatchID, ChangeSeq, DupNo, Operation, IsTestData, EffectiveAt)
    SELECT i.order_id, i.payment_sequential, i.payment_type, i.payment_installments, i.payment_value,
           @BatchID, i.ChangeSeq,
           ROW_NUMBER() OVER (PARTITION BY i.order_id, i.payment_sequential ORDER BY (SELECT NULL)),
           IIF(EXISTS (SELECT 1 FROM stg.Payments p WHERE p.order_id = i.order_id
                       AND p.payment_sequential = i.payment_sequential AND p.ChangeSeq < @CopySeq), 'update', 'insert'),
           i.IsTestData, i.EffectiveAt
    FROM Incoming i;

    /* 6. Reviews of the touched orders */
    WITH LabLatest AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY review_id, order_id ORDER BY ChangeSeq DESC) AS rn
        FROM lab.Reviews WHERE BatchID <= @BatchID),
    Incoming AS (
        SELECT review_id, order_id, review_score, review_comment_title, review_comment_message,
               review_creation_date, review_answer_timestamp,
               @CopySeq AS ChangeSeq, 0 AS IsTestData, CAST(NULL AS DATETIME2(0)) AS EffectiveAt
        FROM src.Reviews WHERE order_id IN (SELECT order_id FROM #RealOrders)
        UNION ALL
        SELECT review_id, order_id, review_score, review_comment_title, review_comment_message,
               review_creation_date, review_answer_timestamp,
               IIF(BatchID = @BatchID, ChangeSeq, @CopySeq), 1, EffectiveAt
        FROM LabLatest WHERE rn = 1 AND order_id IN (SELECT order_id FROM #LabOrders))
    INSERT stg.Reviews (review_id, order_id, review_score, review_comment_title, review_comment_message,
                        review_creation_date, review_answer_timestamp,
                        BatchID, ChangeSeq, DupNo, Operation, IsTestData, EffectiveAt)
    SELECT i.review_id, i.order_id, i.review_score, i.review_comment_title, i.review_comment_message,
           i.review_creation_date, i.review_answer_timestamp,
           @BatchID, i.ChangeSeq,
           ROW_NUMBER() OVER (PARTITION BY i.review_id, i.order_id ORDER BY (SELECT NULL)),
           IIF(EXISTS (SELECT 1 FROM stg.Reviews p WHERE p.review_id = i.review_id
                       AND p.order_id = i.order_id AND p.ChangeSeq < @CopySeq), 'update', 'insert'),
           i.IsTestData, i.EffectiveAt
    FROM Incoming i;

    /* 7. Products of the staged items + LAB product changes of this batch */
    WITH LabLatest AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY product_id ORDER BY ChangeSeq DESC) AS rn
        FROM lab.Products WHERE BatchID <= @BatchID),
    Needed AS (SELECT product_id FROM stg.OrderItems WHERE BatchID = @BatchID),
    Incoming AS (
        SELECT product_id, product_category_name, product_name_lenght, product_description_lenght, product_photos_qty,
               product_weight_g, product_length_cm, product_height_cm, product_width_cm,
               @CopySeq AS ChangeSeq, 0 AS IsTestData, CAST(NULL AS DATETIME2(0)) AS EffectiveAt
        FROM src.Products WHERE product_id IN (SELECT product_id FROM Needed)
        UNION ALL
        SELECT product_id, product_category_name, product_name_lenght, product_description_lenght, product_photos_qty,
               product_weight_g, product_length_cm, product_height_cm, product_width_cm,
               IIF(BatchID = @BatchID, ChangeSeq, @CopySeq), 1, EffectiveAt
        FROM LabLatest WHERE rn = 1 AND (BatchID = @BatchID OR product_id IN (SELECT product_id FROM Needed)))
    INSERT stg.Products (product_id, product_category_name, product_name_lenght, product_description_lenght, product_photos_qty,
                         product_weight_g, product_length_cm, product_height_cm, product_width_cm,
                         BatchID, ChangeSeq, DupNo, Operation, IsTestData, EffectiveAt)
    SELECT i.product_id, i.product_category_name, i.product_name_lenght, i.product_description_lenght, i.product_photos_qty,
           i.product_weight_g, i.product_length_cm, i.product_height_cm, i.product_width_cm,
           @BatchID, i.ChangeSeq,
           ROW_NUMBER() OVER (PARTITION BY i.product_id ORDER BY (SELECT NULL)),
           IIF(EXISTS (SELECT 1 FROM stg.Products p WHERE p.product_id = i.product_id AND p.ChangeSeq < @CopySeq), 'update', 'insert'),
           i.IsTestData, i.EffectiveAt
    FROM Incoming i;

    /* 8. Sellers of the staged items + LAB seller changes of this batch.
          LAB uses the latest state up to this batch, so an old row never replaces a relocation. */
    WITH LabLatest AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY seller_id ORDER BY ChangeSeq DESC) AS rn
        FROM lab.Sellers WHERE BatchID <= @BatchID),
    Needed AS (SELECT seller_id FROM stg.OrderItems WHERE BatchID = @BatchID),
    Incoming AS (
        SELECT seller_id, seller_zip_code_prefix, seller_city, seller_state,
               CAST(NULL AS NVARCHAR(10)) AS original_seller_state,
               @CopySeq AS ChangeSeq, 0 AS IsTestData, CAST(NULL AS DATETIME2(0)) AS EffectiveAt
        FROM src.Sellers WHERE seller_id IN (SELECT seller_id FROM Needed)
        UNION ALL
        SELECT seller_id, seller_zip_code_prefix, seller_city, seller_state, original_seller_state,
               IIF(BatchID = @BatchID, ChangeSeq, @CopySeq), 1, EffectiveAt
        FROM LabLatest WHERE rn = 1 AND (BatchID = @BatchID OR seller_id IN (SELECT seller_id FROM Needed)))
    INSERT stg.Sellers (seller_id, seller_zip_code_prefix, seller_city, seller_state, original_seller_state,
                        BatchID, ChangeSeq, DupNo, Operation, IsTestData, EffectiveAt)
    SELECT i.seller_id, i.seller_zip_code_prefix, i.seller_city, i.seller_state, i.original_seller_state,
           @BatchID, i.ChangeSeq,
           ROW_NUMBER() OVER (PARTITION BY i.seller_id ORDER BY (SELECT NULL)),
           IIF(EXISTS (SELECT 1 FROM stg.Sellers p WHERE p.seller_id = i.seller_id AND p.ChangeSeq < @CopySeq), 'update', 'insert'),
           i.IsTestData, i.EffectiveAt
    FROM Incoming i;

    /* 9. Category labels of the staged products + LAB category changes of this batch */
    WITH LabLatest AS (
        SELECT *, ROW_NUMBER() OVER (PARTITION BY product_category_name ORDER BY ChangeSeq DESC) AS rn
        FROM lab.CategoryTranslation WHERE BatchID <= @BatchID),
    Needed AS (SELECT product_category_name FROM stg.Products WHERE BatchID = @BatchID),
    Incoming AS (
        SELECT product_category_name, product_category_name_english,
               @CopySeq AS ChangeSeq, 0 AS IsTestData, CAST(NULL AS DATETIME2(0)) AS EffectiveAt
        FROM src.CategoryTranslation WHERE product_category_name IN (SELECT product_category_name FROM Needed)
        UNION ALL
        SELECT product_category_name, product_category_name_english,
               IIF(BatchID = @BatchID, ChangeSeq, @CopySeq), 1, EffectiveAt
        FROM LabLatest WHERE rn = 1 AND (BatchID = @BatchID OR product_category_name IN (SELECT product_category_name FROM Needed)))
    INSERT stg.CategoryTranslation (product_category_name, product_category_name_english,
                                    BatchID, ChangeSeq, DupNo, Operation, IsTestData, EffectiveAt)
    SELECT i.product_category_name, i.product_category_name_english,
           @BatchID, i.ChangeSeq,
           ROW_NUMBER() OVER (PARTITION BY i.product_category_name ORDER BY (SELECT NULL)),
           IIF(EXISTS (SELECT 1 FROM stg.CategoryTranslation p WHERE p.product_category_name = i.product_category_name
                       AND p.ChangeSeq < @CopySeq), 'update', 'insert'),
           i.IsTestData, i.EffectiveAt
    FROM Incoming i;
END;
GO
/* =====================================================================================
   VALIDATE: marks bad rows with a reason. No row is deleted.
   Duplicate rule: exact copies -> keep the first row, mark the others.
                   different values for the same key -> reject all of them for review.
   ===================================================================================== */
CREATE OR ALTER PROCEDURE etl.usp_ValidateBatch @BatchID INT, @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Exact NVARCHAR(100) = N'Exact duplicate: first copy kept',
            @Conflict NVARCHAR(100) = N'Conflicting duplicate key: needs a decision';

    UPDATE stg.Orders              SET RejectReason = NULL WHERE BatchID = @BatchID;
    UPDATE stg.OrderItems          SET RejectReason = NULL WHERE BatchID = @BatchID;
    UPDATE stg.Customers           SET RejectReason = NULL WHERE BatchID = @BatchID;
    UPDATE stg.Products            SET RejectReason = NULL WHERE BatchID = @BatchID;
    UPDATE stg.Sellers             SET RejectReason = NULL WHERE BatchID = @BatchID;
    UPDATE stg.CategoryTranslation SET RejectReason = NULL WHERE BatchID = @BatchID;
    UPDATE stg.Payments            SET RejectReason = NULL WHERE BatchID = @BatchID;
    UPDATE stg.Reviews             SET RejectReason = NULL WHERE BatchID = @BatchID;

    /* ---- duplicate source keys ---- */
    WITH D AS (
        SELECT order_id, COUNT(DISTINCT CONCAT(customer_id, '|', order_status, '|', order_purchase_timestamp, '|',
               order_approved_at, '|', order_delivered_carrier_date, '|', order_delivered_customer_date, '|',
               order_estimated_delivery_date)) AS Versions
        FROM stg.Orders WHERE BatchID = @BatchID GROUP BY order_id HAVING COUNT(*) > 1)
    UPDATE s SET RejectReason = IIF(D.Versions = 1, @Exact, @Conflict)
    FROM stg.Orders s JOIN D ON D.order_id = s.order_id
    WHERE s.BatchID = @BatchID AND (D.Versions > 1 OR s.DupNo > 1);

    WITH D AS (
        SELECT order_id, order_item_id, COUNT(DISTINCT CONCAT(product_id, '|', seller_id, '|', shipping_limit_date, '|',
               price, '|', freight_value)) AS Versions
        FROM stg.OrderItems WHERE BatchID = @BatchID GROUP BY order_id, order_item_id HAVING COUNT(*) > 1)
    UPDATE s SET RejectReason = IIF(D.Versions = 1, @Exact, @Conflict)
    FROM stg.OrderItems s JOIN D ON D.order_id = s.order_id AND D.order_item_id = s.order_item_id
    WHERE s.BatchID = @BatchID AND (D.Versions > 1 OR s.DupNo > 1);

    WITH D AS (
        SELECT customer_id, COUNT(DISTINCT CONCAT(customer_unique_id, '|', customer_zip_code_prefix, '|',
               customer_city, '|', customer_state)) AS Versions
        FROM stg.Customers WHERE BatchID = @BatchID GROUP BY customer_id HAVING COUNT(*) > 1)
    UPDATE s SET RejectReason = IIF(D.Versions = 1, @Exact, @Conflict)
    FROM stg.Customers s JOIN D ON D.customer_id = s.customer_id
    WHERE s.BatchID = @BatchID AND (D.Versions > 1 OR s.DupNo > 1);

    WITH D AS (
        SELECT product_id, COUNT(DISTINCT CONCAT(product_category_name, '|', product_name_lenght, '|',
               product_description_lenght, '|', product_photos_qty, '|', product_weight_g, '|', product_length_cm, '|',
               product_height_cm, '|', product_width_cm)) AS Versions
        FROM stg.Products WHERE BatchID = @BatchID GROUP BY product_id HAVING COUNT(*) > 1)
    UPDATE s SET RejectReason = IIF(D.Versions = 1, @Exact, @Conflict)
    FROM stg.Products s JOIN D ON D.product_id = s.product_id
    WHERE s.BatchID = @BatchID AND (D.Versions > 1 OR s.DupNo > 1);

    WITH D AS (
        SELECT seller_id, COUNT(DISTINCT CONCAT(seller_zip_code_prefix, '|', seller_city, '|', seller_state, '|',
               original_seller_state, '|', EffectiveAt)) AS Versions
        FROM stg.Sellers WHERE BatchID = @BatchID GROUP BY seller_id HAVING COUNT(*) > 1)
    UPDATE s SET RejectReason = IIF(D.Versions = 1, @Exact, @Conflict)
    FROM stg.Sellers s JOIN D ON D.seller_id = s.seller_id
    WHERE s.BatchID = @BatchID AND (D.Versions > 1 OR s.DupNo > 1);

    WITH D AS (
        SELECT product_category_name, COUNT(DISTINCT product_category_name_english) AS Versions
        FROM stg.CategoryTranslation WHERE BatchID = @BatchID GROUP BY product_category_name HAVING COUNT(*) > 1)
    UPDATE s SET RejectReason = IIF(D.Versions <= 1, @Exact, @Conflict)
    FROM stg.CategoryTranslation s JOIN D ON D.product_category_name = s.product_category_name
    WHERE s.BatchID = @BatchID AND (D.Versions > 1 OR s.DupNo > 1);

    WITH D AS (
        SELECT order_id, payment_sequential, COUNT(DISTINCT CONCAT(payment_type, '|', payment_installments, '|',
               payment_value)) AS Versions
        FROM stg.Payments WHERE BatchID = @BatchID GROUP BY order_id, payment_sequential HAVING COUNT(*) > 1)
    UPDATE s SET RejectReason = IIF(D.Versions = 1, @Exact, @Conflict)
    FROM stg.Payments s JOIN D ON D.order_id = s.order_id AND D.payment_sequential = s.payment_sequential
    WHERE s.BatchID = @BatchID AND (D.Versions > 1 OR s.DupNo > 1);

    WITH D AS (
        SELECT review_id, order_id, COUNT(DISTINCT CONCAT(review_score, '|', review_comment_title, '|',
               review_comment_message, '|', review_creation_date, '|', review_answer_timestamp)) AS Versions
        FROM stg.Reviews WHERE BatchID = @BatchID GROUP BY review_id, order_id HAVING COUNT(*) > 1)
    UPDATE s SET RejectReason = IIF(D.Versions = 1, @Exact, @Conflict)
    FROM stg.Reviews s JOIN D ON D.review_id = s.review_id AND D.order_id = s.order_id
    WHERE s.BatchID = @BatchID AND (D.Versions > 1 OR s.DupNo > 1);

    /* ---- required fields and data types ---- */
    UPDATE stg.Orders SET RejectReason = N'Missing key, status or purchase timestamp'
    WHERE BatchID = @BatchID AND RejectReason IS NULL
      AND (NULLIF(order_id, N'') IS NULL OR NULLIF(customer_id, N'') IS NULL OR NULLIF(order_status, N'') IS NULL
           OR TRY_CONVERT(DATETIME2(0), order_purchase_timestamp) IS NULL);

    UPDATE stg.Customers SET RejectReason = N'Missing customer_id or customer_unique_id'
    WHERE BatchID = @BatchID AND RejectReason IS NULL
      AND (NULLIF(customer_id, N'') IS NULL OR NULLIF(customer_unique_id, N'') IS NULL);

    UPDATE stg.OrderItems SET RejectReason = N'Missing key, or price/freight missing, not a number or negative'
    WHERE BatchID = @BatchID AND RejectReason IS NULL
      AND (NULLIF(order_id, N'') IS NULL OR ISNULL(TRY_CONVERT(INT, order_item_id), 0) <= 0
           OR ISNULL(TRY_CONVERT(DECIMAL(18,2), price), -1) < 0
           OR ISNULL(TRY_CONVERT(DECIMAL(18,2), freight_value), -1) < 0);

    -- Items need an accepted parent order in the same batch. Orders were validated first.
    UPDATE i SET RejectReason = N'No identifiable parent order'
    FROM stg.OrderItems i
    WHERE i.BatchID = @BatchID AND i.RejectReason IS NULL
      AND NOT EXISTS (SELECT 1 FROM stg.Orders o
                      WHERE o.BatchID = @BatchID AND o.order_id = i.order_id AND o.RejectReason IS NULL);

    UPDATE stg.Products SET RejectReason = N'Missing product_id'
    WHERE BatchID = @BatchID AND RejectReason IS NULL AND NULLIF(product_id, N'') IS NULL;

    UPDATE stg.Sellers SET RejectReason = N'Missing seller_id'
    WHERE BatchID = @BatchID AND RejectReason IS NULL AND NULLIF(seller_id, N'') IS NULL;

    UPDATE stg.CategoryTranslation SET RejectReason = N'Missing category code or English label'
    WHERE BatchID = @BatchID AND RejectReason IS NULL
      AND (NULLIF(TRIM(product_category_name), N'') IS NULL OR NULLIF(TRIM(product_category_name_english), N'') IS NULL);

    UPDATE stg.Payments SET RejectReason = N'Missing key, or payment value missing, not a number or negative'
    WHERE BatchID = @BatchID AND RejectReason IS NULL
      AND (NULLIF(order_id, N'') IS NULL OR TRY_CONVERT(INT, payment_sequential) IS NULL
           OR ISNULL(TRY_CONVERT(DECIMAL(18,2), payment_value), -1) < 0);

    UPDATE stg.Reviews SET RejectReason = N'Missing key, or review score not between 1 and 5'
    WHERE BatchID = @BatchID AND RejectReason IS NULL
      AND (NULLIF(review_id, N'') IS NULL OR NULLIF(order_id, N'') IS NULL
           OR ISNULL(TRY_CONVERT(INT, review_score), 0) NOT BETWEEN 1 AND 5);

    /* ---- keep every rejected row, with its values, in the audit table ---- */
    INSERT etl.DataIssue (RunID, BatchID, TableName, SourceKey, IssueType, Reason, RowData)
    SELECT @RunID, @BatchID, N'stg.Orders', s.order_id, IIF(s.RejectReason = @Exact, 'DUPLICATE', 'REJECT'),
           s.RejectReason, (SELECT s.* FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    FROM stg.Orders s WHERE s.BatchID = @BatchID AND s.RejectReason IS NOT NULL
    UNION ALL
    SELECT @RunID, @BatchID, N'stg.OrderItems', CONCAT(s.order_id, ':', s.order_item_id), IIF(s.RejectReason = @Exact, 'DUPLICATE', 'REJECT'),
           s.RejectReason, (SELECT s.* FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    FROM stg.OrderItems s WHERE s.BatchID = @BatchID AND s.RejectReason IS NOT NULL
    UNION ALL
    SELECT @RunID, @BatchID, N'stg.Customers', s.customer_id, IIF(s.RejectReason = @Exact, 'DUPLICATE', 'REJECT'),
           s.RejectReason, (SELECT s.* FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    FROM stg.Customers s WHERE s.BatchID = @BatchID AND s.RejectReason IS NOT NULL
    UNION ALL
    SELECT @RunID, @BatchID, N'stg.Products', s.product_id, IIF(s.RejectReason = @Exact, 'DUPLICATE', 'REJECT'),
           s.RejectReason, (SELECT s.* FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    FROM stg.Products s WHERE s.BatchID = @BatchID AND s.RejectReason IS NOT NULL
    UNION ALL
    SELECT @RunID, @BatchID, N'stg.Sellers', s.seller_id, IIF(s.RejectReason = @Exact, 'DUPLICATE', 'REJECT'),
           s.RejectReason, (SELECT s.* FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    FROM stg.Sellers s WHERE s.BatchID = @BatchID AND s.RejectReason IS NOT NULL
    UNION ALL
    SELECT @RunID, @BatchID, N'stg.CategoryTranslation', s.product_category_name, IIF(s.RejectReason = @Exact, 'DUPLICATE', 'REJECT'),
           s.RejectReason, (SELECT s.* FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    FROM stg.CategoryTranslation s WHERE s.BatchID = @BatchID AND s.RejectReason IS NOT NULL
    UNION ALL
    SELECT @RunID, @BatchID, N'stg.Payments', CONCAT(s.order_id, ':', s.payment_sequential), IIF(s.RejectReason = @Exact, 'DUPLICATE', 'REJECT'),
           s.RejectReason, (SELECT s.* FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    FROM stg.Payments s WHERE s.BatchID = @BatchID AND s.RejectReason IS NOT NULL
    UNION ALL
    SELECT @RunID, @BatchID, N'stg.Reviews', CONCAT(s.review_id, ':', s.order_id), IIF(s.RejectReason = @Exact, 'DUPLICATE', 'REJECT'),
           s.RejectReason, (SELECT s.* FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
    FROM stg.Reviews s WHERE s.BatchID = @BatchID AND s.RejectReason IS NOT NULL;

    /* ---- warning: a category code without an English translation keeps the code as its label ---- */
    INSERT etl.DataIssue (RunID, BatchID, TableName, SourceKey, IssueType, Reason)
    SELECT @RunID, @BatchID, N'stg.Products', p.CategoryCode, 'WARNING',
           CONCAT(N'No English translation; the code is used as the label. Products: ', COUNT(*))
    FROM stg.vwProducts p
    WHERE p.BatchID = @BatchID AND p.CategoryCode IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM stg.vwCategories c WHERE c.BatchID = @BatchID AND c.CategoryCode = p.CategoryCode)
    GROUP BY p.CategoryCode;
END;
GO

/* ==================== PART 2 of 6: dimensions and snowflake ==================== */
/* ETL step 3: load the dimensions (except DimSeller, see the next seller part) and the snowflake tables.
   Surrogate keys never change: existing rows are updated, new members are inserted.
   "EXISTS (SELECT new values EXCEPT SELECT old values)" is true only when a value changed,
   and it treats two NULLs as equal.                                                     */
USE OlistDW_Project;
GO
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- Saves the row counts of one target table for one run.
CREATE OR ALTER PROCEDURE etl.usp_LogTable
    @RunID INT, @TargetTable NVARCHAR(128), @Inserted INT = 0, @Updated INT = 0, @Rejected INT = 0
AS
BEGIN
    SET NOCOUNT ON;
    INSERT etl.LoadLogDetail (RunID, TargetTable, RowsInserted, RowsUpdated, RowsRejected)
    VALUES (@RunID, @TargetTable, @Inserted, @Updated, @Rejected);
END;
GO
CREATE OR ALTER PROCEDURE etl.usp_LoadDimProduct @BatchID INT, @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Inserted INT, @Updated INT;

    -- SCD Type 1: a corrected category label overwrites the old label on every product of that category.
    UPDATE p
    SET CategoryLabelEN = c.CategoryLabelEN, LastBatchID = @BatchID, UpdatedAt = SYSDATETIME()
    FROM dw.DimProduct p
    JOIN stg.vwCategories c ON c.BatchID = @BatchID AND c.CategoryCode = p.CategoryCode
    WHERE p.CategoryLabelEN <> c.CategoryLabelEN;
    SET @Updated = @@ROWCOUNT;

    SELECT s.ProductID, s.CategoryCode,
           CASE WHEN s.CategoryCode IS NULL THEN N'Unknown'
                ELSE COALESCE(c.CategoryLabelEN, s.CategoryCode) END AS CategoryLabelEN,
           s.WeightG, s.LengthCm, s.HeightCm, s.WidthCm
    INTO #Product
    FROM stg.vwProducts s
    LEFT JOIN stg.vwCategories c ON c.BatchID = s.BatchID AND c.CategoryCode = s.CategoryCode
    WHERE s.BatchID = @BatchID;

    UPDATE d
    SET CategoryCode = s.CategoryCode, CategoryLabelEN = s.CategoryLabelEN, WeightG = s.WeightG,
        LengthCm = s.LengthCm, HeightCm = s.HeightCm, WidthCm = s.WidthCm,
        LastBatchID = @BatchID, UpdatedAt = SYSDATETIME()
    FROM dw.DimProduct d
    JOIN #Product s ON s.ProductID = d.ProductID
    WHERE EXISTS (SELECT s.CategoryCode, s.CategoryLabelEN, s.WeightG, s.LengthCm, s.HeightCm, s.WidthCm
                  EXCEPT
                  SELECT d.CategoryCode, d.CategoryLabelEN, d.WeightG, d.LengthCm, d.HeightCm, d.WidthCm);
    SET @Updated += @@ROWCOUNT;

    INSERT dw.DimProduct (ProductID, CategoryCode, CategoryLabelEN, WeightG, LengthCm, HeightCm, WidthCm,
                          InsertedBatchID, LastBatchID)
    SELECT s.ProductID, s.CategoryCode, s.CategoryLabelEN, s.WeightG, s.LengthCm, s.HeightCm, s.WidthCm,
           @BatchID, @BatchID
    FROM #Product s
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimProduct d WHERE d.ProductID = s.ProductID);
    SET @Inserted = @@ROWCOUNT;

    EXEC etl.usp_LogTable @RunID, N'dw.DimProduct', @Inserted, @Updated;
END;
GO
-- One row per person (customer_unique_id), not per customer_id.
CREATE OR ALTER PROCEDURE etl.usp_LoadDimCustomer @BatchID INT, @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Inserted INT;

    INSERT dw.DimCustomer (BusinessCustomerID, InsertedBatchID)
    SELECT DISTINCT s.BusinessCustomerID, @BatchID
    FROM stg.vwCustomers s
    WHERE s.BatchID = @BatchID
      AND NOT EXISTS (SELECT 1 FROM dw.DimCustomer d WHERE d.BusinessCustomerID = s.BusinessCustomerID);
    SET @Inserted = @@ROWCOUNT;

    EXEC etl.usp_LogTable @RunID, N'dw.DimCustomer', @Inserted;
END;
GO
-- One row per normalized (City, State) pair.
CREATE OR ALTER PROCEDURE etl.usp_LoadDimDeliveryLocation @BatchID INT, @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Inserted INT;

    INSERT dw.DimDeliveryLocation (City, State, InsertedBatchID)
    SELECT DISTINCT s.City, s.State, @BatchID
    FROM stg.vwCustomers s
    WHERE s.BatchID = @BatchID AND s.City IS NOT NULL AND s.State IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM dw.DimDeliveryLocation d WHERE d.City = s.City AND d.State = s.State);
    SET @Inserted = @@ROWCOUNT;

    EXEC etl.usp_LogTable @RunID, N'dw.DimDeliveryLocation', @Inserted;
END;
GO
-- Snowflake: the category label is stored once in sf.DimCategory.
CREATE OR ALTER PROCEDURE etl.usp_LoadSnowflake @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Inserted INT, @Updated INT;

    SELECT DISTINCT CategoryCode, CategoryLabelEN INTO #Category
    FROM dw.DimProduct WHERE CategoryCode IS NOT NULL;

    UPDATE c SET CategoryLabelEN = s.CategoryLabelEN          -- Type 1: one row per category changes
    FROM sf.DimCategory c JOIN #Category s ON s.CategoryCode = c.CategoryCode
    WHERE c.CategoryLabelEN <> s.CategoryLabelEN;
    SET @Updated = @@ROWCOUNT;

    INSERT sf.DimCategory (CategoryCode, CategoryLabelEN)
    SELECT s.CategoryCode, s.CategoryLabelEN FROM #Category s
    WHERE NOT EXISTS (SELECT 1 FROM sf.DimCategory c WHERE c.CategoryCode = s.CategoryCode);
    SET @Inserted = @@ROWCOUNT;
    EXEC etl.usp_LogTable @RunID, N'sf.DimCategory', @Inserted, @Updated;

    SELECT p.ProductKey, p.ProductID, ISNULL(c.CategoryKey, 0) AS CategoryKey,
           p.WeightG, p.LengthCm, p.HeightCm, p.WidthCm
    INTO #Product
    FROM dw.DimProduct p
    LEFT JOIN sf.DimCategory c ON c.CategoryCode = p.CategoryCode
    WHERE p.ProductKey <> 0;

    UPDATE t
    SET CategoryKey = s.CategoryKey, WeightG = s.WeightG, LengthCm = s.LengthCm,
        HeightCm = s.HeightCm, WidthCm = s.WidthCm
    FROM sf.DimProduct t JOIN #Product s ON s.ProductKey = t.ProductKey
    WHERE EXISTS (SELECT s.CategoryKey, s.WeightG, s.LengthCm, s.HeightCm, s.WidthCm
                  EXCEPT
                  SELECT t.CategoryKey, t.WeightG, t.LengthCm, t.HeightCm, t.WidthCm);
    SET @Updated = @@ROWCOUNT;

    INSERT sf.DimProduct (ProductKey, ProductID, CategoryKey, WeightG, LengthCm, HeightCm, WidthCm)
    SELECT s.ProductKey, s.ProductID, s.CategoryKey, s.WeightG, s.LengthCm, s.HeightCm, s.WidthCm
    FROM #Product s
    WHERE NOT EXISTS (SELECT 1 FROM sf.DimProduct t WHERE t.ProductKey = s.ProductKey);
    SET @Inserted = @@ROWCOUNT;
    EXEC etl.usp_LogTable @RunID, N'sf.DimProduct', @Inserted, @Updated;
END;
GO

/* ==================== PART 3 of 6: seller history (SCD Type 0 and 2) ==================== */
/* DimSeller: Slowly Changing Dimensions.
   Type 0  OriginalSellerState: set once, never changed. An attempt is logged and ignored.
   Type 2  City/State: close the current row and insert a new version.
   Effective dates are business dates. LoadedAt and BatchID only say when the row was loaded.
   A version is valid when ValidFrom <= date < ValidTo.                                    */
USE OlistDW_Project;
GO
SET QUOTED_IDENTIFIER ON;   -- required: DimSeller has a filtered index
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE etl.usp_LoadDimSeller @BatchID INT, @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Inserted INT, @Updated INT, @Rejected INT;
    DECLARE @BatchStart DATETIME2(0) = (SELECT PurchaseFrom FROM etl.Batch WHERE BatchID = @BatchID);

    SELECT SellerID, City, State, OriginalSellerState, EffectiveAt, IsExplicitChange
    INTO #Seller
    FROM stg.vwSellers WHERE BatchID = @BatchID;

    /* Type 0: log an attempt to change the original state. Nothing is updated. */
    INSERT etl.DataIssue (RunID, BatchID, TableName, SourceKey, IssueType, Reason)
    SELECT @RunID, @BatchID, N'dw.DimSeller', s.SellerID, 'SCD0_IGNORED',
           CONCAT(N'OriginalSellerState stays ', d.OriginalSellerState, N'; incoming value ', s.OriginalSellerState, N' ignored')
    FROM #Seller s
    JOIN dw.DimSeller d ON d.SellerID = s.SellerID AND d.IsCurrent = 1
    WHERE s.IsExplicitChange = 1 AND s.OriginalSellerState <> d.OriginalSellerState
      AND NOT EXISTS (SELECT 1 FROM etl.DataIssue x          -- a replay does not log it twice
                      WHERE x.IssueType = 'SCD0_IGNORED' AND x.BatchID = @BatchID AND x.SourceKey = s.SellerID);

    /* Sellers whose location differs from the current version */
    SELECT s.SellerID, s.City, s.State, s.EffectiveAt, d.SellerKey AS OldSellerKey,
           d.ValidFrom AS OldValidFrom, d.OriginalSellerState
    INTO #Change
    FROM #Seller s
    JOIN dw.DimSeller d ON d.SellerID = s.SellerID AND d.IsCurrent = 1
    WHERE EXISTS (SELECT s.City, s.State EXCEPT SELECT d.City, d.State);

    -- A change needs a business effective date later than the current version starts.
    INSERT etl.DataIssue (RunID, BatchID, TableName, SourceKey, IssueType, Reason)
    SELECT @RunID, @BatchID, N'dw.DimSeller', SellerID, 'REJECT',
           N'Location change without an effective date after the current ValidFrom'
    FROM #Change WHERE EffectiveAt IS NULL OR EffectiveAt <= OldValidFrom;
    SET @Rejected = @@ROWCOUNT;
    DELETE FROM #Change WHERE EffectiveAt IS NULL OR EffectiveAt <= OldValidFrom;

    /* Type 2, step 1: expire the old version */
    UPDATE d
    SET ValidTo = c.EffectiveAt, IsCurrent = 0, LastBatchID = @BatchID, UpdatedAt = SYSDATETIME()
    FROM dw.DimSeller d JOIN #Change c ON c.OldSellerKey = d.SellerKey;
    SET @Updated = @@ROWCOUNT;

    /* Type 2, step 2: insert the new version. OriginalSellerState is copied (Type 0). */
    INSERT dw.DimSeller (SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent,
                         InsertedBatchID, LastBatchID)
    SELECT SellerID, City, State, OriginalSellerState, EffectiveAt, '9999-12-31', 1, @BatchID, @BatchID
    FROM #Change;
    SET @Inserted = @@ROWCOUNT;

    /* New sellers. B1 starts on 2017-01-01 (teaching baseline). Later batches start at the first
       purchase in the batch, or at an earlier effective date when one is supplied.            */
    SELECT i.SellerID, MIN(o.PurchaseTimestamp) AS FirstPurchase
    INTO #FirstSale                       -- calculated once, then joined (much faster than a CTE here)
    FROM stg.vwOrderItems i
    JOIN stg.vwOrders o ON o.BatchID = i.BatchID AND o.OrderID = i.OrderID
    WHERE i.BatchID = @BatchID
    GROUP BY i.SellerID;

    INSERT dw.DimSeller (SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent,
                         InsertedBatchID, LastBatchID)
    SELECT s.SellerID, s.City, s.State, s.State,
           CASE WHEN @BatchID = 1 THEN CAST('2017-01-01' AS DATETIME2(0))
                WHEN s.EffectiveAt < f.FirstPurchase THEN s.EffectiveAt
                ELSE COALESCE(f.FirstPurchase, s.EffectiveAt, @BatchStart) END,
           '9999-12-31', 1, @BatchID, @BatchID
    FROM #Seller s
    LEFT JOIN #FirstSale f ON f.SellerID = s.SellerID
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimSeller d WHERE d.SellerID = s.SellerID);
    SET @Inserted += @@ROWCOUNT;

    /* Check: effective periods of one seller must not overlap */
    IF EXISTS (SELECT 1 FROM dw.DimSeller a
               JOIN dw.DimSeller b ON b.SellerID = a.SellerID AND b.SellerKey > a.SellerKey
               WHERE a.ValidFrom < b.ValidTo AND b.ValidFrom < a.ValidTo)
        THROW 50010, 'DimSeller has overlapping effective periods.', 1;

    EXEC etl.usp_LogTable @RunID, N'dw.DimSeller', @Inserted, @Updated, @Rejected;
END;
GO

/* ==================== PART 4 of 6: FactSales ==================== */
/* ETL steps 4 and 5: resolve surrogate keys and load dw.FactSales.
   Only items of delivered orders are loaded. Items, payments and reviews are never joined here.
   SellerKey = the seller version valid at the purchase time, even if the order arrives late.
   Existing facts: only changed amounts are updated, so their keys are kept.                  */
USE OlistDW_Project;
GO
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE etl.usp_LoadFactSales @BatchID INT, @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Inserted INT, @Updated INT;

    SELECT i.OrderID, i.OrderItemID,
           CONVERT(INT, CONVERT(CHAR(8), o.PurchaseTimestamp, 112)) AS PurchaseDateKey,
           o.PurchaseTimestamp,
           ISNULL(p.ProductKey, 0)          AS ProductKey,
           ISNULL(c.CustomerKey, 0)         AS CustomerKey,
           ISNULL(s.SellerKey, 0)           AS SellerKey,
           ISNULL(l.DeliveryLocationKey, 0) AS DeliveryLocationKey,
           i.ItemSalesAmount, i.FreightAmount, i.IsTestData
    INTO #Source
    FROM stg.vwOrderItems i
    JOIN stg.vwOrders o
         ON o.BatchID = i.BatchID AND o.OrderID = i.OrderID AND o.OrderStatus = 'delivered'
    LEFT JOIN stg.vwCustomers cu ON cu.BatchID = o.BatchID AND cu.CustomerID = o.CustomerID
    LEFT JOIN dw.DimCustomer c   ON c.BusinessCustomerID = cu.BusinessCustomerID
    LEFT JOIN dw.DimDeliveryLocation l ON l.City = cu.City AND l.State = cu.State  -- location of THIS order
    LEFT JOIN dw.DimProduct p    ON p.ProductID = i.ProductID
    LEFT JOIN dw.DimSeller s     ON s.SellerID = i.SellerID
                                AND o.PurchaseTimestamp >= s.ValidFrom
                                AND o.PurchaseTimestamp <  s.ValidTo
    WHERE i.BatchID = @BatchID;

    CREATE UNIQUE CLUSTERED INDEX CIX_Source ON #Source (OrderID, OrderItemID);

    -- Changed amounts on existing source pairs
    UPDATE f
    SET ItemSalesAmount = s.ItemSalesAmount, FreightAmount = s.FreightAmount,
        LastBatchID = @BatchID, LastRunID = @RunID, UpdatedAt = SYSDATETIME()
    FROM dw.FactSales f
    JOIN #Source s ON s.OrderID = f.OrderID AND s.OrderItemID = f.OrderItemID
    WHERE f.ItemSalesAmount <> s.ItemSalesAmount OR f.FreightAmount <> s.FreightAmount;
    SET @Updated = @@ROWCOUNT;

    -- New source pairs
    INSERT dw.FactSales (OrderID, OrderItemID, PurchaseDateKey, PurchaseTimestamp, ProductKey, CustomerKey,
                         SellerKey, DeliveryLocationKey, ItemSalesAmount, FreightAmount, IsTestData,
                         InsertedBatchID, LastBatchID, LastRunID)
    SELECT s.OrderID, s.OrderItemID, s.PurchaseDateKey, s.PurchaseTimestamp, s.ProductKey, s.CustomerKey,
           s.SellerKey, s.DeliveryLocationKey, s.ItemSalesAmount, s.FreightAmount, s.IsTestData,
           @BatchID, @BatchID, @RunID
    FROM #Source s
    WHERE NOT EXISTS (SELECT 1 FROM dw.FactSales f WHERE f.OrderID = s.OrderID AND f.OrderItemID = s.OrderItemID);
    SET @Inserted = @@ROWCOUNT;

    EXEC etl.usp_LogTable @RunID, N'dw.FactSales', @Inserted, @Updated;
END;
GO

/* ==================== PART 5 of 6: FactProductMonth (Track B) ==================== */
/* Track B: dw.FactProductMonth.
   Only the product-months touched by this run are recomputed from FactSales.
   They are replaced, never added to, so a replay or a correction cannot double the totals.
   MonthStartDateKey = DateKey of the first day of the month (YYYYMM01).                    */
USE OlistDW_Project;
GO
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE etl.usp_LoadFactProductMonth @BatchID INT, @RunID INT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Replaced INT, @Written INT, @New INT;

    SELECT DISTINCT ProductKey, PurchaseDateKey / 100 * 100 + 1 AS MonthStartDateKey, IsTestData
    INTO #Affected
    FROM dw.FactSales WHERE LastRunID = @RunID;

    DELETE m
    FROM dw.FactProductMonth m
    JOIN #Affected a ON a.ProductKey = m.ProductKey AND a.MonthStartDateKey = m.MonthStartDateKey
                    AND a.IsTestData = m.IsTestData;
    SET @Replaced = @@ROWCOUNT;

    INSERT dw.FactProductMonth (ProductKey, MonthStartDateKey, IsTestData, SalesAmount, FreightAmount,
                                ItemCount, DistinctOrderCount, LastBatchID)
    SELECT f.ProductKey, a.MonthStartDateKey, f.IsTestData,
           SUM(f.ItemSalesAmount), SUM(f.FreightAmount), SUM(f.Quantity), COUNT(DISTINCT f.OrderID), @BatchID
    FROM dw.FactSales f
    JOIN #Affected a ON a.ProductKey = f.ProductKey
                    AND a.MonthStartDateKey = f.PurchaseDateKey / 100 * 100 + 1
                    AND a.IsTestData = f.IsTestData
    GROUP BY f.ProductKey, a.MonthStartDateKey, f.IsTestData;
    SET @Written = @@ROWCOUNT;
    SET @New = @Written - @Replaced;

    EXEC etl.usp_LogTable @RunID, N'dw.FactProductMonth', @New, @Replaced;
END;
GO

/* ==================== PART 6 of 6: run one batch: transaction, log, reconcile ==================== */
/* ETL step 6 and orchestration.
   EXEC etl.usp_RunBatch @BatchID = 1;

   - A batch that already succeeded is skipped (safe replay).
   - Batches must run in order.
   - @Force = 1 processes the LAST successful batch again. It must change nothing.
     Older batches cannot be forced: they could bring back an old price or label.
   - @SimulateFailure = 1 raises an error before the end, to test rollback and retry.
   - All data changes of a batch are one transaction. The log row survives a rollback.  */
USE OlistDW_Project;
GO
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- Stops the load when the warehouse does not match the accepted staging rows.
CREATE OR ALTER PROCEDURE etl.usp_Reconcile @BatchID INT
AS
BEGIN
    SET NOCOUNT ON;

    IF EXISTS (
        SELECT i.OrderID, i.OrderItemID, i.ItemSalesAmount, i.FreightAmount
        FROM stg.vwOrderItems i
        JOIN stg.vwOrders o ON o.BatchID = i.BatchID AND o.OrderID = i.OrderID AND o.OrderStatus = 'delivered'
        WHERE i.BatchID = @BatchID
        EXCEPT
        SELECT OrderID, OrderItemID, ItemSalesAmount, FreightAmount FROM dw.FactSales)
        THROW 50020, 'Reconciliation failed: staged delivered items do not match FactSales.', 1;

    IF EXISTS (
        SELECT IsTestData, SUM(ItemSalesAmount), SUM(FreightAmount), SUM(CAST(Quantity AS INT))
        FROM dw.FactSales GROUP BY IsTestData
        EXCEPT
        SELECT IsTestData, SUM(SalesAmount), SUM(FreightAmount), SUM(ItemCount)
        FROM dw.FactProductMonth GROUP BY IsTestData)
        THROW 50021, 'Reconciliation failed: FactProductMonth totals do not match FactSales.', 1;
END;
GO
CREATE OR ALTER PROCEDURE etl.usp_RunBatch
    @BatchID INT, @Force BIT = 0, @SimulateFailure BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Last INT = (SELECT LastSuccessfulBatchID FROM etl.LoadState WHERE StateID = 1);
    DECLARE @RunID INT, @Staged INT, @Rejected INT;

    IF NOT EXISTS (SELECT 1 FROM etl.Batch WHERE BatchID = @BatchID)
        THROW 50030, 'Unknown BatchID. See etl.Batch.', 1;
    IF @Force = 1 AND @BatchID <> @Last
        THROW 50031, 'Only the last successful batch can be forced.', 1;
    IF @BatchID > @Last + 1
        THROW 50032, 'Batches must run in order. An earlier batch has not succeeded yet.', 1;

    IF @BatchID <= @Last AND @Force = 0
    BEGIN
        INSERT etl.LoadLog (BatchID, IsForced, StartTime, EndTime, Status, RowsStaged, RowsInserted, RowsUpdated, RowsRejected)
        VALUES (@BatchID, 0, SYSDATETIME(), SYSDATETIME(), 'Skipped', 0, 0, 0, 0);
        SELECT * FROM etl.LoadLog WHERE RunID = SCOPE_IDENTITY();
        RETURN;
    END;

    -- Loads are run one at a time. A row still marked Running belongs to a run that was cut off
    -- (for example the window was closed), so its transaction was already rolled back.
    UPDATE etl.LoadLog
    SET Status = 'Failed', EndTime = SYSDATETIME(), ErrorText = N'Interrupted before completion'
    WHERE Status = 'Running';

    INSERT etl.LoadLog (BatchID, IsForced, StartTime, Status)
    VALUES (@BatchID, @Force, SYSDATETIME(), 'Running');
    SET @RunID = SCOPE_IDENTITY();

    BEGIN TRY
        BEGIN TRANSACTION;

        EXEC etl.usp_ExtractBatch            @BatchID, @RunID;
        EXEC etl.usp_ValidateBatch           @BatchID, @RunID;
        EXEC etl.usp_LoadDimProduct          @BatchID, @RunID;   -- dimensions before facts
        EXEC etl.usp_LoadDimCustomer         @BatchID, @RunID;
        EXEC etl.usp_LoadDimDeliveryLocation @BatchID, @RunID;
        EXEC etl.usp_LoadDimSeller           @BatchID, @RunID;
        EXEC etl.usp_LoadSnowflake           @RunID;
        EXEC etl.usp_LoadFactSales           @BatchID, @RunID;
        EXEC etl.usp_LoadFactProductMonth    @BatchID, @RunID;

        IF @SimulateFailure = 1
            THROW 50099, 'Simulated failure (test of rollback and retry).', 1;

        EXEC etl.usp_Reconcile @BatchID;

        SELECT @Staged = COUNT(*) FROM etl.vwBatchManifest WHERE BatchID = @BatchID;
        SELECT @Rejected = COUNT(*) FROM etl.DataIssue
        WHERE RunID = @RunID AND IssueType IN ('REJECT', 'DUPLICATE');

        -- The processed-batch marker moves only inside the successful transaction.
        UPDATE etl.LoadState SET LastSuccessfulBatchID = @BatchID, UpdatedAt = SYSDATETIME() WHERE StateID = 1;

        UPDATE etl.LoadLog
        SET Status = 'Success', EndTime = SYSDATETIME(), RowsStaged = @Staged, RowsRejected = @Rejected,
            RowsInserted = (SELECT SUM(RowsInserted) FROM etl.LoadLogDetail WHERE RunID = @RunID),
            RowsUpdated  = (SELECT SUM(RowsUpdated)  FROM etl.LoadLogDetail WHERE RunID = @RunID)
        WHERE RunID = @RunID;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;

        UPDATE etl.LoadLog
        SET Status = 'Failed', EndTime = SYSDATETIME(), ErrorText = ERROR_MESSAGE()
        WHERE RunID = @RunID;
        THROW;
    END CATCH;

    SELECT * FROM etl.LoadLog WHERE RunID = @RunID;
    SELECT TargetTable, RowsInserted, RowsUpdated, RowsRejected
    FROM etl.LoadLogDetail WHERE RunID = @RunID ORDER BY TargetTable;
END;
GO

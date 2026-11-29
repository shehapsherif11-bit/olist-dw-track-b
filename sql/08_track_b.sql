/* TRACK B: update test X1, business questions and batch manifest
   Run after 05_load.sql. Run once after a reset. */

/* ==================== PART 1 of 3: X1 update test and replay ==================== */
/* Track B update test X1 (batch 4). Run after B1-B3.
   A new LAB order purchased on 2017-12-10 arrives late: price 50, freight 5.
   Expected: December 2017 product summary gains 50 sales and 1 item. Replay adds nothing. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
-- X1 source change records (same values every time).
DELETE FROM lab.Customers  WHERE BatchID = 4;
DELETE FROM lab.Orders     WHERE BatchID = 4;
DELETE FROM lab.OrderItems WHERE BatchID = 4;
DELETE FROM lab.Payments   WHERE BatchID = 4;
DELETE FROM lab.Reviews    WHERE BatchID = 4;

IF NOT EXISTS (SELECT 1 FROM etl.Batch WHERE BatchID = 4)
    INSERT etl.Batch (BatchID, BatchName, PurchaseFrom, PurchaseTo, Description)
    VALUES (4, 'X1', NULL, NULL, N'Track B update test: late LAB order for December 2017');

INSERT lab.Customers (customer_id, customer_unique_id, customer_city, customer_state, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_CUST_X1', N'LAB_CUSTOMER_01', N'sao paulo', N'SP', 4, 4001, 'insert');

INSERT lab.Orders (order_id, customer_id, order_status, order_purchase_timestamp, order_approved_at,
                   order_delivered_carrier_date, order_delivered_customer_date, order_estimated_delivery_date,
                   BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_X1', N'LAB_CUST_X1', N'delivered', N'2017-12-10 10:00:00', N'2017-12-10 11:00:00',
        N'2017-12-11 10:00:00', N'2017-12-15 10:00:00', N'2017-12-16 10:00:00', 4, 4002, 'insert');

INSERT lab.OrderItems (order_id, order_item_id, product_id, seller_id, price, freight_value, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_X1', N'1', N'LAB_PRODUCT_01', N'LAB_SELLER_01', N'50.00', N'5.00', 4, 4003, 'insert');

INSERT lab.Payments (order_id, payment_sequential, payment_type, payment_installments, payment_value, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_X1', N'1', N'credit_card', N'1', N'55.00', 4, 4004, 'insert');

INSERT lab.Reviews (review_id, order_id, review_score, review_creation_date, review_answer_timestamp, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_REVIEW_X1', N'LAB_ORDER_X1', N'4', N'2017-12-16 10:00:00', N'2017-12-16 10:00:00', 4, 4005, 'insert');
GO
PRINT '=== BEFORE X1: LAB product-month rows ===';
SELECT p.ProductID, m.MonthStartDateKey, m.SalesAmount, m.FreightAmount, m.ItemCount, m.DistinctOrderCount
FROM dw.FactProductMonth m JOIN dw.DimProduct p ON p.ProductKey = m.ProductKey
WHERE m.IsTestData = 1 ORDER BY m.MonthStartDateKey, p.ProductID;
GO
EXEC etl.usp_RunBatch @BatchID = 4;
EXEC etl.usp_CheckBatch 4;
GO
PRINT '=== REPLAY X1 ===';
EXEC etl.usp_RunBatch @BatchID = 4;
EXEC etl.usp_RunBatch @BatchID = 4, @Force = 1;
EXEC etl.usp_CheckBatch 4;

SELECT l.RunID, d.TargetTable, d.RowsInserted, d.RowsUpdated
FROM etl.LoadLog l JOIN etl.LoadLogDetail d ON d.RunID = l.RunID
WHERE l.BatchID = 4 AND l.IsForced = 1 ORDER BY l.RunID, d.TargetTable;
GO
PRINT '=== AFTER X1: LAB product-month rows ===';
SELECT p.ProductID, m.MonthStartDateKey, m.SalesAmount, m.FreightAmount, m.ItemCount, m.DistinctOrderCount
FROM dw.FactProductMonth m JOIN dw.DimProduct p ON p.ProductKey = m.ProductKey
WHERE m.IsTestData = 1 ORDER BY m.MonthStartDateKey, p.ProductID;

-- Expected versus actual for December 2017.
SELECT CheckName, Expected, Actual, IIF(Expected = Actual, 'PASS', 'FAIL') AS Result
FROM (
    SELECT v.CheckName, v.Expected, v.Actual
    FROM (SELECT COUNT(*) AS RowsFound, SUM(SalesAmount) AS Sales, SUM(FreightAmount) AS Freight,
                 SUM(ItemCount) AS Items, SUM(DistinctOrderCount) AS Orders
          FROM dw.FactProductMonth WHERE IsTestData = 1 AND MonthStartDateKey = 20171201) a
    CROSS APPLY (VALUES
     ('Dec 2017 rows',    CAST(1  AS DECIMAL(18,2)), CAST(a.RowsFound AS DECIMAL(18,2))),
     ('Dec 2017 sales',   CAST(50 AS DECIMAL(18,2)), CAST(a.Sales     AS DECIMAL(18,2))),
     ('Dec 2017 freight', CAST(5  AS DECIMAL(18,2)), CAST(a.Freight   AS DECIMAL(18,2))),
     ('Dec 2017 items',   CAST(1  AS DECIMAL(18,2)), CAST(a.Items     AS DECIMAL(18,2))),
     ('Dec 2017 orders',  CAST(1  AS DECIMAL(18,2)), CAST(a.Orders    AS DECIMAL(18,2)))
    ) v (CheckName, Expected, Actual)) x;

IF NOT EXISTS (SELECT 1 FROM dw.FactProductMonth
               WHERE IsTestData = 1 AND MonthStartDateKey = 20171201
                 AND SalesAmount = 50 AND FreightAmount = 5 AND ItemCount = 1 AND DistinctOrderCount = 1)
    THROW 50103, 'X1 test failed.', 1;

PRINT '=== Reporting views, LAB rows only (test evidence) ===';
SELECT * FROM mart.vwCategoryMonth  WHERE IsTestData = 1 ORDER BY MonthStartDate;
SELECT * FROM mart.vwProductRanking WHERE IsTestData = 1 ORDER BY MonthStartDate, SalesRank;
SELECT BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveAt
FROM etl.vwBatchManifest WHERE BatchID = 4 AND IsTestData = 1 ORDER BY TableName, SourceKey;
GO

/* ==================== PART 2 of 3: three business questions ==================== */
/* Track B: three business queries. Real data only (IsTestData = 0).
   Sales = item price. It excludes freight and is not profit. Currency: BRL.
   Only delivered orders. The data ends in August 2018.                      */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
PRINT '=== Q1a. Which categories contribute most to monthly sales? Top 5 per month ===';
-- Level of detail: month x category.
WITH MonthShare AS (
    SELECT [Year], [Month], CategoryLabelEN, SalesAmount,
           CAST(SalesAmount * 100.0 / NULLIF(SUM(SalesAmount) OVER (PARTITION BY [Year], [Month]), 0)
                AS DECIMAL(9,2)) AS ShareOfMonthPct,
           RANK() OVER (PARTITION BY [Year], [Month] ORDER BY SalesAmount DESC) AS SalesRank
    FROM mart.vwCategoryMonth
    WHERE IsTestData = 0)
SELECT [Year], [Month], SalesRank, CategoryLabelEN, SalesAmount, ShareOfMonthPct
FROM MonthShare
WHERE SalesRank <= 5
ORDER BY [Year], [Month], SalesRank;

PRINT '=== Q1b. Whole period: top 10 categories and how many months each was in the top 5 ===';
WITH MonthRank AS (
    SELECT CategoryLabelEN, SalesAmount,
           RANK() OVER (PARTITION BY [Year], [Month] ORDER BY SalesAmount DESC) AS SalesRank
    FROM mart.vwCategoryMonth
    WHERE IsTestData = 0)
SELECT TOP (10) CategoryLabelEN, SUM(SalesAmount) AS SalesAmount,
       CAST(SUM(SalesAmount) * 100.0 / NULLIF(SUM(SUM(SalesAmount)) OVER (), 0) AS DECIMAL(9,2)) AS ShareOfAllPct,
       SUM(IIF(SalesRank <= 5, 1, 0)) AS MonthsInTop5
FROM MonthRank
GROUP BY CategoryLabelEN
ORDER BY SUM(SalesAmount) DESC;

PRINT '=== Q2. Which products have the largest share of sales inside their category? (whole period) ===';
-- Level of detail: category, with its leading product.
-- Read ProductsInCategory: a category with few products has a high share by nature.
WITH ProductSales AS (
    SELECT CategoryCode, CategoryLabelEN, ProductID, SUM(SalesAmount) AS SalesAmount
    FROM mart.vwProductRanking
    WHERE IsTestData = 0
    GROUP BY CategoryCode, CategoryLabelEN, ProductID),
Shares AS (
    SELECT *,
           SUM(SalesAmount) OVER (PARTITION BY CategoryCode) AS CategorySales,
           COUNT(*)         OVER (PARTITION BY CategoryCode) AS ProductsInCategory,
           RANK()           OVER (PARTITION BY CategoryCode ORDER BY SalesAmount DESC) AS RankInCategory
    FROM ProductSales)
SELECT CategoryLabelEN, ProductID, SalesAmount, CategorySales, ProductsInCategory,
       CAST(SalesAmount * 100.0 / NULLIF(CategorySales, 0) AS DECIMAL(9,2)) AS ShareOfCategoryPct
FROM Shares
WHERE RankInCategory = 1
ORDER BY CategorySales DESC;

PRINT '=== Q3. Which categories gained or lost sales? Jan-Aug 2017 versus Jan-Aug 2018 ===';
-- Matching periods: the same eight months in both years.
WITH Periods AS (
    SELECT CategoryLabelEN,
           SUM(IIF([Year] = 2017, SalesAmount, 0)) AS Sales2017,
           SUM(IIF([Year] = 2018, SalesAmount, 0)) AS Sales2018
    FROM mart.vwCategoryMonth
    WHERE IsTestData = 0 AND [Month] BETWEEN 1 AND 8
    GROUP BY CategoryLabelEN)
SELECT CategoryLabelEN, Sales2017, Sales2018, Sales2018 - Sales2017 AS ChangeAmount,
       CAST((Sales2018 - Sales2017) * 100.0 / NULLIF(Sales2017, 0) AS DECIMAL(12,2)) AS ChangePct,
       CASE WHEN Sales2017 = 0 THEN 'No 2017 base'
            WHEN Sales2018 > Sales2017 THEN 'Gained'
            WHEN Sales2018 < Sales2017 THEN 'Lost'
            ELSE 'No change' END AS Direction
FROM Periods
ORDER BY ChangeAmount DESC;
GO

/* ==================== PART 3 of 3: batch manifest ==================== */
/* Batch manifest export: every LAB record, and record counts for the real Olist data.
   The full manifest is the view etl.vwBatchManifest. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
PRINT '=== LAB records (all) ===';
SELECT b.BatchName, m.TableName, m.SourceKey, m.Operation, m.ChangeSeq, m.EffectiveAt
FROM etl.vwBatchManifest m JOIN etl.Batch b ON b.BatchID = m.BatchID
WHERE m.IsTestData = 1
ORDER BY m.BatchID, m.ChangeSeq, m.TableName, m.SourceKey;

PRINT '=== Real Olist records (counts) ===';
SELECT b.BatchName, m.TableName, m.Operation, COUNT(*) AS Records,
       MIN(m.ChangeSeq) AS FirstChangeSeq, MAX(m.ChangeSeq) AS LastChangeSeq
FROM etl.vwBatchManifest m JOIN etl.Batch b ON b.BatchID = m.BatchID
WHERE m.IsTestData = 0
GROUP BY b.BatchName, m.BatchID, m.TableName, m.Operation
ORDER BY m.BatchID, m.TableName, m.Operation;
GO
